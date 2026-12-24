// Downtify.app — the macOS desktop shell.
//
// Starts the Python server bundled in Contents/Resources (server/ and
// venv/) on 127.0.0.1, shows the web interface in a WKWebView window, and
// stops the server when the app quits. Built by macos/build.sh.
//
// The server picks its own port (Settings > Server, default 8000) and
// writes it to /tmp/downtify.port (downtify/core/server_port.py). The app
// reads that file to find the server and follows a port change.

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#import <signal.h>
#import <unistd.h>

static NSString *const kAppName = @"Downtify";
static NSString *const kPortFile = @"/tmp/downtify.port";

static NSString *NonEmpty(NSString *value) {
    return value.length > 0 ? value : nil;
}

/// Opaque window-coloured view with a spinner and a short message, shown
/// while the server starts (and again while reconnecting).
@interface LoadingView : NSView
- (void)setMessage:(NSString *)text;
@end

@implementation LoadingView {
    NSProgressIndicator *_spinner;
    NSTextField *_label;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    _spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    _spinner.style = NSProgressIndicatorStyleSpinning;
    _spinner.controlSize = NSControlSizeRegular;
    _spinner.indeterminate = YES;
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [_spinner startAnimation:nil];

    _label = [NSTextField
        labelWithString:[NSString stringWithFormat:@"Starting %@…", kAppName]];
    _label.font = [NSFont systemFontOfSize:13];
    _label.textColor = [NSColor secondaryLabelColor];
    _label.alignment = NSTextAlignmentCenter;
    _label.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *stack =
        [NSStackView stackViewWithViews:@[ _spinner, _label ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_spinner.widthAnchor constraintEqualToConstant:24],
        [_spinner.heightAnchor constraintEqualToConstant:24],
    ]];
    return self;
}

- (BOOL)isOpaque {
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    [[NSColor windowBackgroundColor] setFill];
    NSRectFill(dirtyRect);
}

- (void)setMessage:(NSString *)text {
    _label.stringValue = text;
}

@end

@interface DowntifyAppDelegate
    : NSObject <NSApplicationDelegate, WKUIDelegate, WKNavigationDelegate,
                WKDownloadDelegate>
@end

@implementation DowntifyAppDelegate {
    NSWindow *_window;
    WKWebView *_webView;
    LoadingView *_loading;
    NSTask *_server;
    NSFileHandle *_logHandle;
    NSInteger _currentPort;
    NSURL *_baseURL;
    NSTimer *_portTimer;
    NSTimer *_waitTimer;
    NSDate *_deadline;
    BOOL _shuttingDown;
    BOOL _ready;
    BOOL _failed;
    BOOL _probing;
    NSMutableDictionary<NSValue *, NSURL *> *_downloadTargets;
}

// MARK: - Lifecycle

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [self buildMenu];
    [self createWindow];
    [NSApp activateIgnoringOtherApps:YES];
    NSString *error = [self startServer];
    if (error) {
        [self failWithTitle:[NSString stringWithFormat:@"%@ could not start",
                                                       kAppName]
                     message:error];
        return;
    }
    [self startWaiting];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self stopServer];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:
    (NSApplication *)sender {
    return YES;
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender
                    hasVisibleWindows:(BOOL)flag {
    if (!flag) [_window makeKeyAndOrderFront:nil];
    return YES;
}

- (BOOL)applicationSupportsSecureRestorableState:(NSApplication *)app {
    return YES;
}

// MARK: - Window

- (void)createWindow {
    NSRect frame = NSMakeRect(0, 0, 1320, 860);
    NSWindowStyleMask style = NSWindowStyleMaskTitled |
                              NSWindowStyleMaskClosable |
                              NSWindowStyleMaskMiniaturizable |
                              NSWindowStyleMaskResizable;
    NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
                                                styleMask:style
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    win.title = kAppName;
    win.minSize = NSMakeSize(900, 600);
    win.releasedWhenClosed = NO;
    win.tabbingMode = NSWindowTabbingModeDisallowed;
    win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;

    WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
    config.websiteDataStore = [WKWebsiteDataStore defaultDataStore];
    config.preferences.javaScriptCanOpenWindowsAutomatically = YES;
    // The player plays the next queued song without a click.
    config.mediaTypesRequiringUserActionForPlayback =
        WKAudiovisualMediaTypeNone;

    WKWebView *web = [[WKWebView alloc] initWithFrame:frame
                                        configuration:config];
    web.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    web.UIDelegate = self;
    web.navigationDelegate = self;
    web.allowsBackForwardNavigationGestures = YES;

    NSView *container = [[NSView alloc] initWithFrame:frame];
    container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [container addSubview:web];
    LoadingView *overlay = [[LoadingView alloc] initWithFrame:frame];
    overlay.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [container addSubview:overlay];

    win.contentView = container;
    if (![win setFrameUsingName:@"DowntifyMainWindow"]) {
        [win center];
    }
    [win setFrameAutosaveName:@"DowntifyMainWindow"];
    [win makeKeyAndOrderFront:nil];

    _window = win;
    _webView = web;
    _loading = overlay;
}

// MARK: - Server

- (NSURL *)logFileURL {
    NSURL *home = [[NSFileManager defaultManager] homeDirectoryForCurrentUser];
    return [[home URLByAppendingPathComponent:@"Library/Logs/Downtify"
                                    isDirectory:YES]
        URLByAppendingPathComponent:@"server.log"];
}

/// Starts the bundled server. Returns the reason it could not start, or
/// nil when it is running.
- (NSString *)startServer {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *resources = [[NSBundle mainBundle] resourceURL];
    if (!resources) {
        return @"The app bundle is incomplete (no Resources folder).";
    }
    NSURL *python = [resources URLByAppendingPathComponent:@"venv/bin/python"];
    NSURL *serverDir = [resources URLByAppendingPathComponent:@"server"];
    NSURL *guiDir = [serverDir URLByAppendingPathComponent:@"frontend/dist"];
    if (![fm isExecutableFileAtPath:python.path]) {
        return @"The Python runtime is missing from the app bundle. "
               @"Rebuild the app with macos/build.sh.";
    }
    if (![fm
            fileExistsAtPath:[serverDir URLByAppendingPathComponent:@"main.py"]
                                 .path]) {
        return @"The Downtify server files are missing from the app bundle. "
               @"Rebuild the app with macos/build.sh.";
    }
    if (![fm
            fileExistsAtPath:[guiDir URLByAppendingPathComponent:@"index.html"]
                                 .path]) {
        return @"The web interface was not built. "
               @"Rebuild the app with macos/build.sh.";
    }

    NSMutableDictionary *env =
        [[[NSProcessInfo processInfo] environment] mutableCopy];
    NSURL *home = [fm homeDirectoryForCurrentUser];
    NSString *dataDir =
        NonEmpty(env[@"DATABASE_DIR"]) ?:
        [home URLByAppendingPathComponent:
                  @"Library/Application Support/Downtify"]
            .path;
    NSString *downloadDir =
        NonEmpty(env[@"DOWNLOAD_DIR"]) ?:
        [home URLByAppendingPathComponent:@"Music/Downtify"].path;
    NSError *dirError = nil;
    if (![fm createDirectoryAtPath:dataDir
       withIntermediateDirectories:YES
                        attributes:nil
                             error:&dirError]) {
        return [NSString
            stringWithFormat:@"Could not create the data folder %@: %@",
                             dataDir, dirError.localizedDescription];
    }
    if (![fm createDirectoryAtPath:downloadDir
       withIntermediateDirectories:YES
                        attributes:nil
                             error:&dirError]) {
        return [NSString
            stringWithFormat:@"Could not create the music folder %@: %@",
                             downloadDir, dirError.localizedDescription];
    }

    env[@"DATABASE_DIR"] = dataDir;
    env[@"DOWNLOAD_DIR"] = downloadDir;
    env[@"WEB_GUI_LOCATION"] =
        NonEmpty(env[@"WEB_GUI_LOCATION"]) ?: guiDir.path;
    env[@"DOWNTIFY_LOG_LEVEL"] =
        NonEmpty(env[@"DOWNTIFY_LOG_LEVEL"]) ?: @"info";
    env[@"PYTHONUNBUFFERED"] = @"1";
    env[@"PYTHONDONTWRITEBYTECODE"] = @"1";
    [env removeObjectForKey:@"VIRTUAL_ENV"];
    [env removeObjectForKey:@"PYTHONHOME"];
    // Finder starts an app with a minimal PATH. The bundle carries its own
    // ffmpeg and ffprobe (Contents/Resources/bin) so downloads work without
    // Homebrew; Homebrew's folders stay as a fallback (deno, other tools).
    NSURL *binDir = [resources URLByAppendingPathComponent:@"bin"];
    NSString *path = NonEmpty(env[@"PATH"]) ?: @"/usr/bin:/bin:/usr/sbin:/sbin";
    env[@"PATH"] = [@[
        binDir.path, @"/opt/homebrew/bin", @"/usr/local/bin", path
    ] componentsJoinedByString:@":"];

    NSMutableArray<NSString *> *args = [@[ @"main.py", @"web" ] mutableCopy];
    // The desktop app listens on this Mac only. Set HOST (0.0.0.0) to let
    // phones on the network reach it.
    NSString *host = NonEmpty(env[@"HOST"]);
    if (!host) {
        [args addObjectsFromArray:@[ @"--host", @"127.0.0.1" ]];
    }
    // No sign-in on a private desktop app (DOWNTIFY_DISABLE_AUTH): the
    // window opens straight on the home page. Only when nobody else can
    // reach it; the server's sign-in stays on for HOST=0.0.0.0 unless
    // DOWNTIFY_DISABLE_AUTH is passed too.
    BOOL localOnly = !host || [host isEqualToString:@"127.0.0.1"] ||
                     [host isEqualToString:@"localhost"] ||
                     [host isEqualToString:@"::1"];
    if (localOnly && !NonEmpty(env[@"DOWNTIFY_DISABLE_AUTH"])) {
        env[@"DOWNTIFY_DISABLE_AUTH"] = @"true";
    }

    NSURL *logURL = [self logFileURL];
    if (![fm createDirectoryAtURL:[logURL URLByDeletingLastPathComponent]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:&dirError]) {
        return [NSString stringWithFormat:@"Could not create the log folder: %@",
                                          dirError.localizedDescription];
    }
    [fm createFileAtPath:logURL.path contents:nil attributes:nil];
    _logHandle = [NSFileHandle fileHandleForWritingAtPath:logURL.path];
    if (!_logHandle) {
        return [NSString
            stringWithFormat:@"Could not open %@ for writing.", logURL.path];
    }

    // A port file left by an earlier run would point at nothing.
    [fm removeItemAtPath:kPortFile error:NULL];

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = python;
    task.arguments = args;
    task.currentDirectoryURL = serverDir;
    task.environment = env;
    task.standardOutput = _logHandle;
    task.standardError = _logHandle;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    __weak DowntifyAppDelegate *weakSelf = self;
    task.terminationHandler = ^(NSTask *finished) {
        int status = finished.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            DowntifyAppDelegate *strong = weakSelf;
            if (!strong || strong->_shuttingDown || !strong->_ready) return;
            [strong
                failWithTitle:
                    [NSString stringWithFormat:@"The %@ server stopped",
                                               kAppName]
                     message:[NSString
                                 stringWithFormat:
                                     @"The server exited unexpectedly "
                                      "(status %d).\nThe log shows why.",
                                     status]];
        });
    };
    if (![task launchAndReturnError:&dirError]) {
        return [NSString stringWithFormat:@"Could not start the server: %@",
                                          dirError.localizedDescription];
    }
    _server = task;
    return nil;
}

- (NSInteger)readRuntimePort {
    NSString *text = [NSString stringWithContentsOfFile:kPortFile
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    if (!text) return 0;
    NSString *trimmed = [text
        stringByTrimmingCharactersInSet:[NSCharacterSet
                                            whitespaceAndNewlineCharacterSet]];
    return trimmed.integerValue;
}

/// Polls until the server answers on the port it wrote, then shows the
/// web interface.
- (void)startWaiting {
    _deadline = [NSDate dateWithTimeIntervalSinceNow:90];
    _waitTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                  target:self
                                                selector:@selector(waitTick)
                                                userInfo:nil
                                                 repeats:YES];
}

- (void)waitTick {
    if (_shuttingDown || _failed) {
        [_waitTimer invalidate];
        _waitTimer = nil;
        return;
    }
    if (_server && !_server.running) {
        int status = _server.terminationStatus;
        [_waitTimer invalidate];
        _waitTimer = nil;
        [self failWithTitle:[NSString stringWithFormat:@"%@ could not start",
                                                       kAppName]
                     message:[NSString
                                 stringWithFormat:
                                     @"The server stopped before it was ready "
                                      "(status %d).\nAnother program may be "
                                      @"using the port, or the log shows the "
                                      @"cause.",
                                     status]];
        return;
    }
    if ([[NSDate date] timeIntervalSinceDate:_deadline] > 0) {
        [_waitTimer invalidate];
        _waitTimer = nil;
        [self failWithTitle:
                  [NSString stringWithFormat:@"%@ did not start in time",
                                             kAppName]
                     message:@"The server did not answer within 90 seconds."];
        return;
    }
    NSInteger port = [self readRuntimePort];
    if (port > 0 && !_probing) {
        _probing = YES;
        [self probePort:port];
    }
}

- (void)probePort:(NSInteger)port {
    NSURL *url = [NSURL
        URLWithString:[NSString
                          stringWithFormat:@"http://127.0.0.1:%ld/api/health",
                                           (long)port]];
    NSMutableURLRequest *request = [NSMutableURLRequest
        requestWithURL:url
           cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData
       timeoutInterval:2];
    __weak DowntifyAppDelegate *weakSelf = self;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession]
        dataTaskWithRequest:request
          completionHandler:^(NSData *data, NSURLResponse *response,
                              NSError *error) {
            BOOL ok = error == nil &&
                      [response isKindOfClass:[NSHTTPURLResponse class]];
            dispatch_async(dispatch_get_main_queue(), ^{
                DowntifyAppDelegate *strong = weakSelf;
                if (!strong) return;
                strong->_probing = NO;
                if (ok && !strong->_ready && !strong->_shuttingDown &&
                    !strong->_failed) {
                    [strong->_waitTimer invalidate];
                    strong->_waitTimer = nil;
                    [strong becomeReady];
                }
            });
          }];
    [task resume];
}

- (void)becomeReady {
    _ready = YES;
    [self followPortForced:YES];
    [self startPortWatcher];
}

- (void)loadRootPort:(NSInteger)port {
    NSURL *url = [NSURL
        URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%ld/",
                                                 (long)port]];
    if (!url) return;
    _currentPort = port;
    _baseURL = url;
    [_webView loadRequest:[NSURLRequest requestWithURL:url]];
}

/// Loads the web interface on the port the server uses. A change of port
/// (Settings > Server, "Save and restart") reloads on the new one.
- (void)followPortForced:(BOOL)force {
    NSInteger port = [self readRuntimePort];
    if (port <= 0) return;
    if (_server && !_server.running) return;
    if (port == _currentPort && !force) return;
    if (!force) {
        // The page itself follows a restart; let that navigation finish
        // before stepping in.
        if (_webView.isLoading) return;
        if (_webView.URL.port.integerValue == port) {
            _currentPort = port;
            _baseURL = [NSURL
                URLWithString:[NSString
                                  stringWithFormat:@"http://127.0.0.1:%ld/",
                                                   (long)port]];
            return;
        }
    }
    [self loadRootPort:port];
}

- (void)startPortWatcher {
    [_portTimer invalidate];
    _portTimer = [NSTimer timerWithTimeInterval:1.5
                                         target:self
                                       selector:@selector(portTick)
                                       userInfo:nil
                                        repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_portTimer
                              forMode:NSRunLoopCommonModes];
}

- (void)portTick {
    if (_shuttingDown) return;
    [self followPortForced:NO];
}

/// Stops the server: SIGTERM first (graceful shutdown), SIGKILL when it
/// does not answer in four seconds.
- (void)stopServer {
    _shuttingDown = YES;
    [_portTimer invalidate];
    _portTimer = nil;
    [_waitTimer invalidate];
    _waitTimer = nil;
    NSTask *task = _server;
    _server = nil;
    if (task && task.running) {
        [task terminate];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:4];
        while (task.running && [deadline timeIntervalSinceNow] > 0) {
            [NSThread sleepForTimeInterval:0.05];
        }
        if (task.running) {
            kill(task.processIdentifier, SIGKILL);
        }
    }
    [_logHandle closeFile];
    _logHandle = nil;
}

- (void)failWithTitle:(NSString *)title message:(NSString *)message {
    if (_failed) return;
    _failed = YES;
    [self stopServer];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleCritical;
    alert.messageText = title;
    alert.informativeText =
        [NSString stringWithFormat:@"%@\n\nLog file: %@", message,
                                   [self logFileURL].path];
    [alert addButtonWithTitle:@"Show Log"];
    [alert addButtonWithTitle:@"Quit"];
    NSModalResponse response = [alert runModal];
    if (response == NSAlertFirstButtonReturn) {
        [[NSWorkspace sharedWorkspace] openURL:[self logFileURL]];
    }
    [NSApp terminate:nil];
}

// MARK: - Navigation

- (BOOL)isLocalURL:(NSURL *)url {
    NSString *host = url.host.lowercaseString;
    return host != nil && ([host isEqualToString:@"127.0.0.1"] ||
                           [host isEqualToString:@"localhost"] ||
                           [host isEqualToString:@"::1"]);
}

- (void)openExternally:(NSURL *)url {
    NSString *scheme = url.scheme.lowercaseString;
    if (!([scheme isEqualToString:@"http"] ||
          [scheme isEqualToString:@"https"] ||
          [scheme isEqualToString:@"mailto"])) {
        return;
    }
    [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
                    decisionHandler:
                        (void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *url = navigationAction.request.URL;
    if (!url) {
        decisionHandler(WKNavigationActionPolicyAllow);
        return;
    }
    NSString *scheme = url.scheme.lowercaseString;
    NSArray<NSString *> *allowed =
        @[ @"http", @"https", @"about", @"blob", @"data" ];
    if (![allowed containsObject:scheme]) {
        // mailto:, tel:, music apps opened from a "buy" link...
        [self openExternally:url];
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    BOOL mainFrame = navigationAction.targetFrame.isMainFrame;
    if (mainFrame &&
        ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) &&
        ![self isLocalURL:url]) {
        // Links to Spotify, YouTube, Bandcamp... leave the app.
        [self openExternally:url];
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}

- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationResponse:(WKNavigationResponse *)navigationResponse
                      decisionHandler:
                          (void (^)(WKNavigationResponsePolicy))decisionHandler {
    NSString *header = @"";
    if ([navigationResponse.response
            isKindOfClass:[NSHTTPURLResponse class]]) {
        NSString *value =
            [(NSHTTPURLResponse *)navigationResponse.response
                valueForHTTPHeaderField:@"Content-Disposition"];
        header = value.lowercaseString ?: @"";
    }
    if ([header containsString:@"attachment"] ||
        !navigationResponse.canShowMIMEType) {
        decisionHandler(WKNavigationResponsePolicyDownload);
    } else {
        decisionHandler(WKNavigationResponsePolicyAllow);
    }
}

- (WKWebView *)webView:(WKWebView *)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)navigationAction
                    windowFeatures:(WKWindowFeatures *)windowFeatures {
    NSURL *url = navigationAction.request.URL;
    if (url) {
        NSString *scheme = url.scheme.lowercaseString;
        if ([self isLocalURL:url] &&
            ([scheme isEqualToString:@"http"] ||
             [scheme isEqualToString:@"https"])) {
            [webView loadRequest:[NSURLRequest requestWithURL:url]];
        } else {
            [self openExternally:url];
        }
    }
    return nil;
}

- (void)webView:(WKWebView *)webView
    didFinishNavigation:(WKNavigation *)navigation {
    _loading.hidden = YES;
}

- (void)webView:(WKWebView *)webView
       didFailNavigation:(WKNavigation *)navigation
               withError:(NSError *)error {
    [self scheduleRetry:error];
}

- (void)webView:(WKWebView *)webView
    didFailProvisionalNavigation:(WKNavigation *)navigation
                       withError:(NSError *)error {
    [self scheduleRetry:error];
}

/// Retries a page that could not load: the server may be restarting on
/// another port (Settings > Server).
- (void)scheduleRetry:(NSError *)error {
    if ([error.domain isEqualToString:NSURLErrorDomain] &&
        error.code == NSURLErrorCancelled) {
        return;
    }
    // WebKitErrorFrameLoadInterruptedByPolicyChange: a download or a
    // cancelled navigation, not a failure.
    if ([error.domain isEqualToString:@"WebKitErrorDomain"] &&
        error.code == 102) {
        return;
    }
    if (_shuttingDown || !_ready) return;
    _loading.hidden = NO;
    [_loading
        setMessage:[NSString stringWithFormat:@"Connecting to %@…", kAppName]];
    __weak DowntifyAppDelegate *weakSelf = self;
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
            DowntifyAppDelegate *strong = weakSelf;
            if (!strong || strong->_shuttingDown ||
                strong->_webView.isLoading) {
                return;
            }
            NSInteger port = [strong readRuntimePort];
            if (port <= 0) port = strong->_currentPort;
            if (port != strong->_currentPort) {
                [strong loadRootPort:port];
            } else if (strong->_webView.URL.port.integerValue == port) {
                [strong->_webView reload];
            } else {
                [strong loadRootPort:port];
            }
        });
}

// MARK: - Downloads (exports, backups, M3U...)

- (void)webView:(WKWebView *)webView
    navigationAction:(WKNavigationAction *)navigationAction
     didBecomeDownload:(WKDownload *)download {
    download.delegate = self;
}

- (void)webView:(WKWebView *)webView
    navigationResponse:(WKNavigationResponse *)navigationResponse
       didBecomeDownload:(WKDownload *)download {
    download.delegate = self;
}

- (void)download:(WKDownload *)download
    decideDestinationUsingResponse:(NSURLResponse *)response
                  suggestedFilename:(NSString *)suggestedFilename
                completionHandler:(void (^)(NSURL *_Nullable))completionHandler {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *dir =
        [fm URLsForDirectory:NSDownloadsDirectory inDomains:NSUserDomainMask]
            .firstObject;
    if (!dir) {
        dir = [[fm homeDirectoryForCurrentUser]
            URLByAppendingPathComponent:@"Downloads"];
    }
    NSURL *destination = [dir URLByAppendingPathComponent:suggestedFilename];
    NSString *base = destination.URLByDeletingPathExtension.lastPathComponent;
    NSString *ext = destination.pathExtension;
    // Never overwrite: name (1), name (2)...
    int counter = 1;
    while ([fm fileExistsAtPath:destination.path]) {
        NSString *name =
            ext.length > 0 ?
                [NSString stringWithFormat:@"%@ (%d).%@", base, counter, ext] :
                [NSString stringWithFormat:@"%@ (%d)", base, counter];
        destination = [dir URLByAppendingPathComponent:name];
        counter++;
    }
    if (!_downloadTargets) {
        _downloadTargets = [NSMutableDictionary dictionary];
    }
    _downloadTargets[[NSValue valueWithPointer:(__bridge void *)download]] =
        destination;
    completionHandler(destination);
}

- (void)downloadDidFinish:(WKDownload *)download {
    NSValue *key = [NSValue valueWithPointer:(__bridge void *)download];
    NSURL *url = _downloadTargets[key];
    [_downloadTargets removeObjectForKey:key];
    if (url) {
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[ url ]];
    }
}

- (void)download:(WKDownload *)download
    didFailWithError:(NSError *)error
          resumeData:(nullable NSData *)resumeData {
    [_downloadTargets
        removeObjectForKey:[NSValue valueWithPointer:(__bridge void *)download]];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = @"The download failed";
    alert.informativeText = error.localizedDescription ?: @"";
    [alert addButtonWithTitle:@"OK"];
    if (_window) {
        [alert beginSheetModalForWindow:_window completionHandler:nil];
    } else {
        [alert runModal];
    }
}

// MARK: - File pickers (cookies.txt, covers, backups...)

- (void)webView:(WKWebView *)webView
    runOpenPanelWithParameters:(WKOpenPanelParameters *)parameters
              initiatedByFrame:(WKFrameInfo *)frame
             completionHandler:
                 (void (^)(NSArray<NSURL *> *_Nullable))completionHandler {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = parameters.allowsDirectories;
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection;
    [panel beginSheetModalForWindow:_window
                  completionHandler:^(NSModalResponse response) {
                      completionHandler(response == NSModalResponseOK ?
                                            panel.URLs :
                                            nil);
                  }];
}

// MARK: - Menu

- (NSMenuItem *)addItemTo:(NSMenu *)menu
                    title:(NSString *)title
                   action:(SEL)action
                      key:(NSString *)key
                   target:(id)target {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                 action:action
                                          keyEquivalent:key];
    item.target = target;
    [menu addItem:item];
    return item;
}

- (void)buildMenu {
    NSMenu *main = [[NSMenu alloc] init];

    NSMenuItem *appTop = [[NSMenuItem alloc] init];
    [main addItem:appTop];
    NSMenu *appMenu = [[NSMenu alloc] init];
    appTop.submenu = appMenu;
    [self addItemTo:appMenu
             title:[@"About " stringByAppendingString:kAppName]
            action:@selector(orderFrontStandardAboutPanel:)
               key:@""
            target:NSApp];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [self addItemTo:appMenu
             title:[@"Hide " stringByAppendingString:kAppName]
            action:@selector(hide:)
               key:@"h"
            target:NSApp];
    NSMenuItem *hideOthers = [self addItemTo:appMenu
                                      title:@"Hide Others"
                                     action:@selector(hideOtherApplications:)
                                        key:@"h"
                                     target:NSApp];
    hideOthers.keyEquivalentModifierMask =
        NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [self addItemTo:appMenu
             title:@"Show All"
            action:@selector(unhideAllApplications:)
               key:@""
            target:NSApp];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [self addItemTo:appMenu
             title:[@"Quit " stringByAppendingString:kAppName]
            action:@selector(terminate:)
               key:@"q"
            target:NSApp];

    NSMenuItem *editTop = [[NSMenuItem alloc] init];
    [main addItem:editTop];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    editTop.submenu = editMenu;
    [self addItemTo:editMenu
             title:@"Undo"
            action:NSSelectorFromString(@"undo:")
               key:@"z"
            target:nil];
    NSMenuItem *redo = [self addItemTo:editMenu
                                 title:@"Redo"
                                action:NSSelectorFromString(@"redo:")
                                   key:@"z"
                                target:nil];
    redo.keyEquivalentModifierMask =
        NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [editMenu addItem:[NSMenuItem separatorItem]];
    [self addItemTo:editMenu
             title:@"Cut"
            action:NSSelectorFromString(@"cut:")
               key:@"x"
            target:nil];
    [self addItemTo:editMenu
             title:@"Copy"
            action:NSSelectorFromString(@"copy:")
               key:@"c"
            target:nil];
    [self addItemTo:editMenu
             title:@"Paste"
            action:NSSelectorFromString(@"paste:")
               key:@"v"
            target:nil];
    [self addItemTo:editMenu
             title:@"Select All"
            action:NSSelectorFromString(@"selectAll:")
               key:@"a"
            target:nil];

    NSMenuItem *viewTop = [[NSMenuItem alloc] init];
    [main addItem:viewTop];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
    viewTop.submenu = viewMenu;
    [self addItemTo:viewMenu
             title:@"Reload"
            action:@selector(reloadPage)
               key:@"r"
            target:self];
    NSMenuItem *browser = [self addItemTo:viewMenu
                                    title:@"Open in Browser"
                                   action:@selector(openInBrowser)
                                      key:@"o"
                                   target:self];
    browser.keyEquivalentModifierMask =
        NSEventModifierFlagCommand | NSEventModifierFlagShift;

    NSMenuItem *windowTop = [[NSMenuItem alloc] init];
    [main addItem:windowTop];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    windowTop.submenu = windowMenu;
    [self addItemTo:windowMenu
             title:@"Minimize"
            action:@selector(performMiniaturize:)
               key:@"m"
            target:nil];
    [self addItemTo:windowMenu
             title:@"Zoom"
            action:@selector(performZoom:)
               key:@""
            target:nil];
    [self addItemTo:windowMenu
             title:@"Close"
            action:@selector(performClose:)
               key:@"w"
            target:nil];
    NSApp.windowsMenu = windowMenu;

    NSMenuItem *helpTop = [[NSMenuItem alloc] init];
    [main addItem:helpTop];
    NSMenu *helpMenu = [[NSMenu alloc] initWithTitle:@"Help"];
    helpTop.submenu = helpMenu;
    [self addItemTo:helpMenu
             title:[kAppName stringByAppendingString:@" Documentation"]
            action:@selector(openDocs)
               key:@""
            target:self];
    NSApp.helpMenu = helpMenu;

    NSApp.mainMenu = main;
}

- (void)reloadPage {
    if (_webView.URL) {
        [_webView reload];
    } else {
        NSInteger port = [self readRuntimePort];
        if (port > 0) [self loadRootPort:port];
    }
}

- (void)openInBrowser {
    if (_baseURL) {
        NSInteger port = _webView.URL.port.integerValue;
        NSURL *url = port > 0 ?
            [NSURL URLWithString:[NSString
                                     stringWithFormat:@"http://127.0.0.1:%ld/",
                                                      (long)port]] :
            _baseURL;
        [[NSWorkspace sharedWorkspace] openURL:url ?: _baseURL];
    }
}

- (void)openDocs {
    NSURL *url =
        [NSURL URLWithString:@"https://downtify.henriquesebastiao.com/"];
    if (url) [[NSWorkspace sharedWorkspace] openURL:url];
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        DowntifyAppDelegate *delegate = [[DowntifyAppDelegate alloc] init];
        // NSApplication does not retain its delegate.
        static DowntifyAppDelegate *keepAlive;
        keepAlive = delegate;
        app.delegate = delegate;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        [app run];
    }
    return 0;
}
