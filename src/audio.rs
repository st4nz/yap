use std::cell::UnsafeCell;
use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
use std::sync::Arc;

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{SampleFormat, Stream};

const TARGET_SR: f64 = 16_000.0;
// Power-of-two capacity: ~1 s of 16 kHz mono f32 audio (64 KB).
// Worker loop drains every 20 ms, so 1 s provides 50× headroom.
const RING_CAP: usize = 16_384;
const RING_MASK: usize = RING_CAP - 1;

static MIC_LEVEL_BITS: AtomicU32 = AtomicU32::new(0);

pub fn mic_level() -> f32 {
    f32::from_bits(MIC_LEVEL_BITS.load(Ordering::Relaxed))
}

struct RingBuf {
    data: Box<[UnsafeCell<f32>; RING_CAP]>,
    head: AtomicUsize, // written only by producer (audio callback)
    tail: AtomicUsize, // written only by consumer (worker thread)
}

// SAFETY: SPSC protocol ensures producer writes slots in [head, tail + CAP)
// while consumer only reads slots in [tail, head), synchronized by Acquire/Release.
unsafe impl Send for RingBuf {}
unsafe impl Sync for RingBuf {}

impl RingBuf {
    fn new() -> Self {
        let vec: Vec<UnsafeCell<f32>> = (0..RING_CAP).map(|_| UnsafeCell::new(0.0)).collect();
        let data: Box<[UnsafeCell<f32>; RING_CAP]> = vec
            .into_boxed_slice()
            .try_into()
            .unwrap_or_else(|_| unreachable!());
        Self {
            data,
            head: AtomicUsize::new(0),
            tail: AtomicUsize::new(0),
        }
    }

    #[inline]
    fn push(&self, sample: f32) -> bool {
        let head = self.head.load(Ordering::Relaxed);
        let tail = self.tail.load(Ordering::Acquire);
        if head.wrapping_sub(tail) >= RING_CAP {
            return false;
        }
        unsafe { *self.data[head & RING_MASK].get() = sample };
        self.head.store(head.wrapping_add(1), Ordering::Release);
        true
    }

    fn drain_into(&self, dst: &mut Vec<f32>) -> usize {
        let mut tail = self.tail.load(Ordering::Relaxed);
        let head = self.head.load(Ordering::Acquire);
        let count = head.wrapping_sub(tail);
        if count == 0 {
            return 0;
        }
        dst.reserve(count);
        for _ in 0..count {
            let s = unsafe { *self.data[tail & RING_MASK].get() };
            dst.push(s);
            tail = tail.wrapping_add(1);
        }
        self.tail.store(tail, Ordering::Release);
        count
    }
}

pub struct Capture {
    _stream: Option<Stream>,
    ring: Arc<RingBuf>,
}

impl Capture {
    /// Stops the CoreAudio stream immediately (turns off the orange mic dot).
    pub fn stop(&mut self) {
        self._stream.take();
        MIC_LEVEL_BITS.store(0.0f32.to_bits(), Ordering::Relaxed);
    }

    /// Drains all buffered 16 kHz mono samples into `dst` without reallocating `dst` when sized.
    pub fn drain_into(&self, dst: &mut Vec<f32>) -> usize {
        self.ring.drain_into(dst)
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        self.stop();
    }
}

struct StreamingResampler {
    ratio: f64,
    phase: f64,
    prev: Option<f32>,
    in_len: usize,
    pos: usize,
    rms_sum_sq: f32,
    rms_count: usize,
}

impl StreamingResampler {
    fn new(in_rate: u32) -> Self {
        Self {
            ratio: in_rate as f64 / TARGET_SR,
            phase: 0.0,
            prev: None,
            in_len: 0,
            pos: 0,
            rms_sum_sq: 0.0,
            rms_count: 0,
        }
    }

    fn begin_block(&mut self, frames: usize) {
        self.in_len = frames;
        self.pos = 0;
        self.rms_sum_sq = 0.0;
        self.rms_count = 0;
    }

    #[inline]
    fn push_frame(&mut self, sample: f32, ring: &RingBuf) {
        if (self.ratio - 1.0).abs() < 1e-6 {
            ring.push(sample);
            self.rms_sum_sq += sample * sample;
            self.rms_count += 1;
            self.prev = Some(sample);
            self.pos += 1;
            return;
        }

        let prev = self.prev.unwrap_or(sample);
        let cur_idx = self.pos as f64;
        while self.phase <= cur_idx {
            let frac = (self.phase - (cur_idx - 1.0)) as f32;
            let interp = if self.pos == 0 && self.prev.is_none() {
                sample
            } else {
                prev + (sample - prev) * frac.clamp(0.0, 1.0)
            };
            ring.push(interp);
            self.rms_sum_sq += interp * interp;
            self.rms_count += 1;
            self.phase += self.ratio;
        }

        self.prev = Some(sample);
        self.pos += 1;
    }

    fn end_block(&mut self) {
        if (self.ratio - 1.0).abs() >= 1e-6 {
            // Keep phase in (-1.0, ...) so fractional positions between the previous
            // block's last sample (index -1) and this block's sample 0 stay exact.
            self.phase -= self.in_len as f64;
        }
        if self.rms_count > 0 {
            let rms = (self.rms_sum_sq / self.rms_count as f32).sqrt();
            let norm = (rms * 6.5).clamp(0.0, 1.0);
            MIC_LEVEL_BITS.store(norm.to_bits(), Ordering::Relaxed);
        }
    }
}

pub fn start_capture() -> Result<Capture, String> {
    let host = cpal::default_host();
    let device = host
        .default_input_device()
        .ok_or_else(|| "no default microphone input device found".to_string())?;
    let cfg = device
        .default_input_config()
        .map_err(|e| format!("failed to query mic config: {e}"))?;

    let channels = cfg.channels() as usize;
    let in_rate = cfg.sample_rate().0;
    let format = cfg.sample_format();
    let stream_cfg = cfg.into();

    let ring = Arc::new(RingBuf::new());
    let ring_cb = Arc::clone(&ring);
    let err_fn = |err| eprintln!("mic error: {err}");
    let inv_ch = 1.0 / channels.max(1) as f32;

    let stream = match format {
        SampleFormat::F32 => {
            let mut rs = StreamingResampler::new(in_rate);
            device.build_input_stream(
                &stream_cfg,
                move |data: &[f32], _| {
                    let frames = data.len() / channels;
                    rs.begin_block(frames);
                    for frame in data.chunks_exact(channels) {
                        let mut sum = 0.0f32;
                        for &s in frame {
                            sum += s;
                        }
                        rs.push_frame(sum * inv_ch, &ring_cb);
                    }
                    rs.end_block();
                },
                err_fn,
                None,
            )
        }
        SampleFormat::I16 => {
            let mut rs = StreamingResampler::new(in_rate);
            device.build_input_stream(
                &stream_cfg,
                move |data: &[i16], _| {
                    let frames = data.len() / channels;
                    rs.begin_block(frames);
                    for frame in data.chunks_exact(channels) {
                        let mut sum = 0.0f32;
                        for &s in frame {
                            sum += s as f32 / 32_768.0;
                        }
                        rs.push_frame(sum * inv_ch, &ring_cb);
                    }
                    rs.end_block();
                },
                err_fn,
                None,
            )
        }
        SampleFormat::U16 => {
            let mut rs = StreamingResampler::new(in_rate);
            device.build_input_stream(
                &stream_cfg,
                move |data: &[u16], _| {
                    let frames = data.len() / channels;
                    rs.begin_block(frames);
                    for frame in data.chunks_exact(channels) {
                        let mut sum = 0.0f32;
                        for &s in frame {
                            sum += (s as f32 - 32_768.0) / 32_768.0;
                        }
                        rs.push_frame(sum * inv_ch, &ring_cb);
                    }
                    rs.end_block();
                },
                err_fn,
                None,
            )
        }
        other => return Err(format!("unsupported mic sample format: {other:?}")),
    }
    .map_err(|e| format!("failed to open mic stream: {e}"))?;

    stream
        .play()
        .map_err(|e| format!("failed to start mic stream: {e}"))?;

    Ok(Capture {
        _stream: Some(stream),
        ring,
    })
}

#[cfg(test)]
mod tests {
    use super::{RingBuf, StreamingResampler, RING_CAP};

    #[test]
    fn ring_preserves_fifo_across_wraparound() {
        let ring = RingBuf::new();
        let mut out = Vec::new();
        for i in 0..(RING_CAP - 10) {
            assert!(ring.push(i as f32));
        }
        assert_eq!(ring.drain_into(&mut out), RING_CAP - 10);
        out.clear();

        // Push past the end of the underlying buffer to verify mask wraparound.
        for i in 0..100 {
            assert!(ring.push(i as f32));
        }
        assert_eq!(ring.drain_into(&mut out), 100);
        assert_eq!(out[0], 0.0);
        assert_eq!(out[99], 99.0);
    }

    #[test]
    fn resampler_downsamples_48k_to_16k_continuously() {
        let ring = RingBuf::new();
        let mut rs = StreamingResampler::new(48_000);
        let mut out = Vec::new();

        rs.begin_block(480);
        for i in 0..480 {
            rs.push_frame(i as f32 / 480.0, &ring);
        }
        rs.end_block();

        let n1 = ring.drain_into(&mut out);
        assert!((159..=161).contains(&n1), "got {n1}");

        out.clear();
        rs.begin_block(480);
        for i in 480..960 {
            rs.push_frame(i as f32 / 480.0, &ring);
        }
        rs.end_block();

        let n2 = ring.drain_into(&mut out);
        assert!((159..=161).contains(&n2), "got {n2}");
    }

    #[test]
    fn resampler_handles_44k1_non_integer_ratio() {
        let ring = RingBuf::new();
        let mut rs = StreamingResampler::new(44_100);
        let mut out = Vec::new();
        let mut total = 0usize;

        // 10 blocks of 441 frames = 0.1 s -> expect ~1600 output samples.
        for b in 0..10 {
            rs.begin_block(441);
            for i in 0..441 {
                rs.push_frame((b * 441 + i) as f32 / 4410.0, &ring);
            }
            rs.end_block();
            total += ring.drain_into(&mut out);
        }
        assert!((1598..=1602).contains(&total), "got {total}");
        // Verify monotonically non-decreasing ramp across block boundaries.
        for w in out.windows(2) {
            assert!(w[1] >= w[0] - 1e-5, "non-monotonic: {} -> {}", w[0], w[1]);
        }
    }
}
