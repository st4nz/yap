#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

static NSString *const kLatestReleaseURL = @"https://api.github.com/repos/st4nz/yap/releases/latest";
static const NSTimeInterval kCheckIntervalSecs = 5.0 * 3600.0; // 5 hours
static const NSTimeInterval kInitialDelaySecs = 15.0;

static BOOL g_checking = NO;
static BOOL g_installing = NO;
static NSTimer *g_update_timer = nil;

static void vk_activate_for_alert(void) {
    if (@available(macOS 14.0, *)) {
        [NSApp activate];
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
    }
}

static NSString *vk_current_version(void) {
    NSString *v = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    return (v.length > 0) ? v : @"0.0.0";
}

static NSArray<NSNumber *> *vk_parse_semver(NSString *raw) {
    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([s hasPrefix:@"v"] || [s hasPrefix:@"V"]) {
        s = [s substringFromIndex:1];
    }
    // Strip pre-release or build metadata (-beta, +build).
    NSRange cut = [s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"-+"]];
    if (cut.location != NSNotFound) {
        s = [s substringToIndex:cut.location];
    }
    NSMutableArray<NSNumber *> *parts = [NSMutableArray array];
    for (NSString *p in [s componentsSeparatedByString:@"."]) {
        [parts addObject:@([p integerValue])];
    }
    while (parts.count < 3) {
        [parts addObject:@(0)];
    }
    return parts;
}

static BOOL vk_is_newer_version(NSString *remote, NSString *current) {
    NSArray<NSNumber *> *r = vk_parse_semver(remote);
    NSArray<NSNumber *> *c = vk_parse_semver(current);
    NSUInteger n = MAX(r.count, c.count);
    for (NSUInteger i = 0; i < n; i++) {
        NSInteger rv = (i < r.count) ? r[i].integerValue : 0;
        NSInteger cv = (i < c.count) ? c[i].integerValue : 0;
        if (rv != cv) {
            return rv > cv;
        }
    }
    return NO;
}

static void vk_show_info_alert(NSString *title, NSString *message) {
    dispatch_async(dispatch_get_main_queue(), ^{
        vk_activate_for_alert();
        NSAlert *alert = [[NSAlert alloc] init];
        alert.alertStyle = NSAlertStyleInformational;
        alert.messageText = title;
        alert.informativeText = message;
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
    });
}

static int vk_run_tool(NSString *launchPath, NSArray<NSString *> *args) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:launchPath];
    task.arguments = args;
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        NSLog(@"[yap] updater failed to launch %@: %@", launchPath, err.localizedDescription);
        return -1;
    }
    [task waitUntilExit];
    return task.terminationStatus;
}

static void vk_detach_dmg(NSString *mountDir) {
    vk_run_tool(@"/usr/bin/hdiutil", @[@"detach", mountDir, @"-quiet", @"-force"]);
    [[NSFileManager defaultManager] removeItemAtPath:mountDir error:nil];
}

static void vk_install_dmg(NSString *dmgPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *appPath = [[NSBundle mainBundle] bundlePath];
    if (![appPath hasSuffix:@".app"]) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:dmgPath]];
        vk_show_info_alert(@"Update Downloaded", @"Open the mounted disk image and drag Yap.app into Applications.");
        g_installing = NO;
        return;
    }

    NSString *parentDir = [appPath stringByDeletingLastPathComponent];
    if (![fm isWritableFileAtPath:parentDir]) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:dmgPath]];
        vk_show_info_alert(@"Manual Install Needed", @"Yap doesn't have write permission to its folder. Drag Yap.app from the opened disk image into Applications.");
        g_installing = NO;
        return;
    }

    NSString *mountDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"yap-mount-%@", [[NSUUID UUID] UUIDString]]];
    if (![fm createDirectoryAtPath:mountDir withIntermediateDirectories:YES attributes:nil error:nil]) {
        vk_show_info_alert(@"Update Failed", @"Could not create a temporary mount folder.");
        g_installing = NO;
        return;
    }

    int rc = vk_run_tool(@"/usr/bin/hdiutil", @[@"attach", @"-nobrowse", @"-readonly", @"-quiet", @"-mountpoint", mountDir, dmgPath]);
    if (rc != 0) {
        [fm removeItemAtPath:mountDir error:nil];
        vk_show_info_alert(@"Update Failed", @"Could not mount the downloaded disk image.");
        g_installing = NO;
        return;
    }

    NSString *srcApp = [mountDir stringByAppendingPathComponent:@"Yap.app"];
    NSString *srcBin = [srcApp stringByAppendingPathComponent:@"Contents/MacOS/yap"];
    if (![fm fileExistsAtPath:srcBin]) {
        vk_detach_dmg(mountDir);
        vk_show_info_alert(@"Update Failed", @"The downloaded disk image does not contain Yap.app.");
        g_installing = NO;
        return;
    }

    NSString *stagingApp = [parentDir stringByAppendingPathComponent:@".Yap.app.update"];
    NSString *backupApp = [parentDir stringByAppendingPathComponent:@".Yap.app.backup"];
    [fm removeItemAtPath:stagingApp error:nil];
    [fm removeItemAtPath:backupApp error:nil];

    rc = vk_run_tool(@"/usr/bin/ditto", @[srcApp, stagingApp]);
    vk_detach_dmg(mountDir);
    if (rc != 0) {
        [fm removeItemAtPath:stagingApp error:nil];
        vk_show_info_alert(@"Update Failed", @"Could not copy the new Yap.app bundle.");
        g_installing = NO;
        return;
    }

    // Spawn a detached shell helper using positional args ($1..$5) to swap after exit.
    NSString *pidStr = [NSString stringWithFormat:@"%d", getpid()];
    NSString *script =
        @"while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; "
         "rm -rf \"$4\"; "
         "if mv \"$2\" \"$4\"; then "
         "  if mv \"$3\" \"$2\"; then "
         "    rm -rf \"$4\" \"$5\"; "
         "    open \"$2\"; "
         "  else "
         "    mv \"$4\" \"$2\"; "
         "    rm -rf \"$3\"; "
         "    open \"$2\"; "
         "  fi; "
         "else "
         "  rm -rf \"$3\"; "
         "fi";

    NSTask *swapTask = [[NSTask alloc] init];
    swapTask.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
    swapTask.arguments = @[@"-c", script, @"yap-updater", pidStr, appPath, stagingApp, backupApp, dmgPath];
    swapTask.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    swapTask.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *err = nil;
    if (![swapTask launchAndReturnError:&err]) {
        [fm removeItemAtPath:stagingApp error:nil];
        vk_show_info_alert(@"Update Failed", @"Could not start the update installer.");
        g_installing = NO;
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp terminate:nil];
    });
}

static void vk_download_and_install(NSString *dmgURLStr, NSString *tagName) {
    if (g_installing) return;
    NSURL *url = [NSURL URLWithString:dmgURLStr];
    if (!url || ![[url.scheme lowercaseString] isEqualToString:@"https"]) {
        vk_show_info_alert(@"Update Failed", @"Invalid download URL.");
        return;
    }
    g_installing = YES;

    NSURLSession *session = [NSURLSession sharedSession];
    NSURLSessionDownloadTask *task = [session downloadTaskWithURL:url
                                                completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        if (error || !location || (http && http.statusCode != 200)) {
            g_installing = NO;
            vk_show_info_alert(@"Download Failed", error ? error.localizedDescription : @"GitHub returned an error while downloading the update.");
            return;
        }

        NSString *safeTag = [[tagName stringByReplacingOccurrencesOfString:@"/" withString:@"-"]
                             stringByReplacingOccurrencesOfString:@".." withString:@""];
        NSString *dmgPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"YapUpdate-%@.dmg", safeTag]];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:dmgPath error:nil];

        NSError *mvErr = nil;
        if (![fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:dmgPath] error:&mvErr]) {
            g_installing = NO;
            vk_show_info_alert(@"Download Failed", mvErr.localizedDescription ?: @"Could not save the update file.");
            return;
        }

        NSDictionary *attrs = [fm attributesOfItemAtPath:dmgPath error:nil];
        if ([attrs fileSize] == 0) {
            [fm removeItemAtPath:dmgPath error:nil];
            g_installing = NO;
            vk_show_info_alert(@"Download Failed", @"The downloaded disk image was empty.");
            return;
        }

        vk_install_dmg(dmgPath);
    }];
    [task resume];
}

static void vk_prompt_update(NSString *tagName, NSString *currentVer, NSString *dmgURL, NSString *htmlURL, NSString *body) {
    dispatch_async(dispatch_get_main_queue(), ^{
        vk_activate_for_alert();
        NSAlert *alert = [[NSAlert alloc] init];
        alert.alertStyle = NSAlertStyleInformational;
        alert.messageText = [NSString stringWithFormat:@"Yap %@ is available", tagName];

        NSMutableString *info = [NSMutableString stringWithFormat:
            @"You're running %@. Install the latest release from GitHub now?", currentVer];
        if (body.length > 0) {
            NSString *clean = [body stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (clean.length > 240) {
                clean = [[clean substringToIndex:240] stringByAppendingString:@"…"];
            }
            if (clean.length > 0) {
                [info appendFormat:@"\n\n%@", clean];
            }
        }
        alert.informativeText = info;

        [alert addButtonWithTitle:@"Install Update"];
        [alert addButtonWithTitle:@"Later"];
        if (htmlURL.length > 0) {
            [alert addButtonWithTitle:@"View Release"];
        }

        NSModalResponse resp = [alert runModal];
        if (resp == NSAlertFirstButtonReturn) {
            vk_download_and_install(dmgURL, tagName);
        } else if (resp == NSAlertThirdButtonReturn && htmlURL.length > 0) {
            NSURL *page = [NSURL URLWithString:htmlURL];
            if (page && [[page.scheme lowercaseString] isEqualToString:@"https"]) {
                [[NSWorkspace sharedWorkspace] openURL:page];
            }
        }
    });
}

static void vk_check_updates(BOOL userInitiated) {
    if (g_checking || g_installing) return;
    g_checking = YES;

    NSString *currentVer = vk_current_version();
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kLatestReleaseURL]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:15.0];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:[NSString stringWithFormat:@"Yap/%@", currentVer] forHTTPHeaderField:@"User-Agent"];

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
                                                                 completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        g_checking = NO;
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;

        if (error || !http) {
            if (userInitiated) {
                vk_show_info_alert(@"Update Check Failed", error.localizedDescription ?: @"Could not reach GitHub.");
            }
            return;
        }
        if (http.statusCode == 404) {
            if (userInitiated) {
                vk_show_info_alert(@"No Releases Yet", @"No GitHub release has been published for st4nz/yap yet.");
            }
            return;
        }
        if (http.statusCode != 200 || !data) {
            if (userInitiated) {
                vk_show_info_alert(@"Update Check Failed", [NSString stringWithFormat:@"GitHub returned HTTP %ld.", (long)http.statusCode]);
            }
            return;
        }

        NSError *jsonErr = nil;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];
        if (jsonErr || ![json isKindOfClass:[NSDictionary class]]) {
            if (userInitiated) {
                vk_show_info_alert(@"Update Check Failed", @"Could not parse GitHub release metadata.");
            }
            return;
        }

        NSString *tagName = [json[@"tag_name"] isKindOfClass:[NSString class]] ? json[@"tag_name"] : @"";
        if (tagName.length == 0) {
            if (userInitiated) {
                vk_show_info_alert(@"You're Up to Date", [NSString stringWithFormat:@"Yap %@ is the latest version.", currentVer]);
            }
            return;
        }

        if (!vk_is_newer_version(tagName, currentVer)) {
            if (userInitiated) {
                vk_show_info_alert(@"You're Up to Date", [NSString stringWithFormat:@"Yap %@ is the latest version.", currentVer]);
            }
            return;
        }

        NSString *dmgURL = nil;
        NSArray *assets = [json[@"assets"] isKindOfClass:[NSArray class]] ? json[@"assets"] : @[];
        for (id item in assets) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSString *name = [item[@"name"] isKindOfClass:[NSString class]] ? item[@"name"] : @"";
            NSString *dl = [item[@"browser_download_url"] isKindOfClass:[NSString class]] ? item[@"browser_download_url"] : @"";
            if ([[name lowercaseString] hasSuffix:@".dmg"] && [[dl lowercaseString] hasPrefix:@"https://"]) {
                dmgURL = dl;
                break;
            }
        }

        NSString *htmlURL = [json[@"html_url"] isKindOfClass:[NSString class]] ? json[@"html_url"] : nil;
        NSString *body = [json[@"body"] isKindOfClass:[NSString class]] ? json[@"body"] : nil;

        if (!dmgURL) {
            if (userInitiated) {
                vk_show_info_alert(
                    [NSString stringWithFormat:@"Yap %@ is available", tagName],
                    @"This release does not include a .dmg installer yet. Check GitHub Releases."
                );
            }
            return;
        }

        vk_prompt_update(tagName, currentVer, dmgURL, htmlURL, body);
    }];
    [task resume];
}

void vk_updater_start(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_update_timer) return;

        // First check shortly after launch (never blocks startup).
        NSTimer *initial = [NSTimer scheduledTimerWithTimeInterval:kInitialDelaySecs
                                                           repeats:NO
                                                             block:^(NSTimer *t) {
            (void)t;
            vk_check_updates(NO);
        }];
        initial.tolerance = 5.0;

        // Repeat every 5 hours.
        NSTimer *repeat = [NSTimer scheduledTimerWithTimeInterval:kCheckIntervalSecs
                                                          repeats:YES
                                                            block:^(NSTimer *t) {
            (void)t;
            vk_check_updates(NO);
        }];
        repeat.tolerance = 600.0;
        g_update_timer = repeat;
    });
}

void vk_updater_check_now(void) {
    vk_check_updates(YES);
}
