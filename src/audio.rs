use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::mpsc::Sender;

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{SampleFormat, Stream};

const TARGET_SR: f64 = 16_000.0;

static MIC_LEVEL_BITS: AtomicU32 = AtomicU32::new(0);

pub fn mic_level() -> f32 {
    f32::from_bits(MIC_LEVEL_BITS.load(Ordering::Relaxed))
}

fn store_rms(samples: &[f32]) {
    if samples.is_empty() {
        return;
    }
    let sum_sq: f32 = samples.iter().map(|&s| s * s).sum();
    let rms = (sum_sq / samples.len() as f32).sqrt();
    // Map typical speech RMS (~0.01–0.20) smoothly into 0.0..=1.0.
    let norm = (rms * 6.5).clamp(0.0, 1.0);
    MIC_LEVEL_BITS.store(norm.to_bits(), Ordering::Relaxed);
}

pub struct Capture {
    _stream: Stream,
}

impl Drop for Capture {
    fn drop(&mut self) {
        MIC_LEVEL_BITS.store(0.0f32.to_bits(), Ordering::Relaxed);
    }
}

struct Resampler {
    ratio: f64,
    phase: f64,
    prev: Option<f32>,
}

impl Resampler {
    fn new(in_rate: u32) -> Self {
        Self {
            ratio: in_rate as f64 / TARGET_SR,
            phase: 0.0,
            prev: None,
        }
    }

    fn process(&mut self, input: &[f32], out: &mut Vec<f32>) {
        if input.is_empty() {
            return;
        }
        if (self.ratio - 1.0).abs() < 1e-6 {
            out.extend_from_slice(input);
            return;
        }

        let mut prev = self.prev.unwrap_or(input[0]);
        let mut idx = self.phase;
        let len = input.len() as f64;

        while idx < len {
            let i = idx.floor() as isize;
            let frac = (idx - i as f64) as f32;
            let s0 = if i <= 0 { prev } else { input[(i - 1) as usize] };
            let s1 = input[i.max(0) as usize];
            out.push(s0 + (s1 - s0) * frac);
            idx += self.ratio;
        }

        self.phase = idx - len;
        prev = *input.last().unwrap();
        self.prev = Some(prev);
    }
}

pub fn start_capture(tx: Sender<Vec<f32>>) -> Result<Capture, String> {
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

    let err_fn = |err| eprintln!("mic error: {err}");

    let stream = match format {
        SampleFormat::F32 => {
            let mut rs = Resampler::new(in_rate);
            device.build_input_stream(
                &stream_cfg,
                move |data: &[f32], _| {
                    let mono: Vec<f32> = data
                        .chunks(channels)
                        .map(|frame| frame.iter().copied().sum::<f32>() / channels as f32)
                        .collect();
                    let mut out = Vec::with_capacity((mono.len() as f64 / rs.ratio) as usize + 2);
                    rs.process(&mono, &mut out);
                    if !out.is_empty() {
                        store_rms(&out);
                        let _ = tx.send(out);
                    }
                },
                err_fn,
                None,
            )
        }
        SampleFormat::I16 => {
            let mut rs = Resampler::new(in_rate);
            device.build_input_stream(
                &stream_cfg,
                move |data: &[i16], _| {
                    let mono: Vec<f32> = data
                        .chunks(channels)
                        .map(|frame| {
                            frame.iter().map(|&s| s as f32 / 32_768.0).sum::<f32>()
                                / channels as f32
                        })
                        .collect();
                    let mut out = Vec::with_capacity((mono.len() as f64 / rs.ratio) as usize + 2);
                    rs.process(&mono, &mut out);
                    if !out.is_empty() {
                        store_rms(&out);
                        let _ = tx.send(out);
                    }
                },
                err_fn,
                None,
            )
        }
        SampleFormat::U16 => {
            let mut rs = Resampler::new(in_rate);
            device.build_input_stream(
                &stream_cfg,
                move |data: &[u16], _| {
                    let mono: Vec<f32> = data
                        .chunks(channels)
                        .map(|frame| {
                            frame
                                .iter()
                                .map(|&s| (s as f32 - 32_768.0) / 32_768.0)
                                .sum::<f32>()
                                / channels as f32
                        })
                        .collect();
                    let mut out = Vec::with_capacity((mono.len() as f64 / rs.ratio) as usize + 2);
                    rs.process(&mono, &mut out);
                    if !out.is_empty() {
                        store_rms(&out);
                        let _ = tx.send(out);
                    }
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

    Ok(Capture { _stream: stream })
}
