// Claude iOS 17 Fix for Safari: the Claude Web app's iOS 17.3 style fix, applied to Safari.
//
// WebKit in iOS 17.3 crashes on parts of claude.ai's CSS (relative colours, :has() selectors; see
// Shared/style-fix.js). Loaded into Safari (and SafariViewService, which shows Safari views in
// other apps), this tweak adds the same two pieces the app uses to every web view Safari makes:
//   - a content rule list that stops WebKit loading style sheets from Claude's own servers on
//     Claude's sites, so it never parses the originals;
//   - Shared/style-fix.js at document start on those sites, which loads the sheets itself, renames
//     what crashes WebKit, and adds the corrected CSS to the page.
// Other sites can be added on the phone: shake in Safari. On those, every https style sheet gets the
// same treatment. Anywhere else nothing happens.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import "StyleFixJS.h"

static NSString *const kMessageHandlerName = @"claudeWebStyleSheet";
static NSString *const kRuleListIdentifier = @"ClaudeWebSafariFix";
static NSString *const kLogPrefix = @"[ClaudeWebSafariFix]";

// Web views share user content controllers; each one is set up once and remembered (weakly).
static NSHashTable<WKUserContentController *> *configuredControllers;
static WKContentRuleList *ruleList;
static BOOL compilingRuleList;
static id<WKScriptMessageHandlerWithReply> styleSheetFetcher;
static NSString *const kSitesRuleListIdentifier = @"ClaudeWebSafariFixSites";
static NSString *const kSitesKey = @"ClaudeWebFixSites";
static NSString *const kScriptMarker = @"/*ClaudeWebSafariFix*/";
static WKContentRuleList *sitesRuleList;
static NSString *scriptSource;

#pragma mark - The added sites

// Kept in this app's own settings, so Safari and Safari views in other apps each have their own list.
static NSArray<NSString *> *Sites(void) {
    return [NSUserDefaults.standardUserDefaults stringArrayForKey:kSitesKey] ?: @[];
}

// "https://www.GitHub.com/x" -> "github.com"; nil for anything that isn't a host name.
static NSString *CleanSite(NSString *text) {
    text = [text.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (![text containsString:@"://"]) text = [@"https://" stringByAppendingString:text ?: @""];
    NSString *host = [NSURL URLWithString:text].host;
    if ([host hasPrefix:@"www."]) host = [host substringFromIndex:4];
    NSRange match = [host ?: @"" rangeOfString:@"^[a-z0-9-]+(\\.[a-z0-9-]+)+$" options:NSRegularExpressionSearch];
    return match.location == NSNotFound ? nil : host;
}

static BOOL IsListedHost(NSString *host) {
    host = host.lowercaseString;
    for (NSString *site in Sites()) {
        if ([host isEqualToString:site] || [host hasSuffix:[@"." stringByAppendingString:site]]) return YES;
    }
    return NO;
}

#pragma mark - What goes into the page

static BOOL IsClaudeHost(NSString *host) {
    host = host.lowercaseString;
    for (NSString *domain in @[@"claude.ai", @"claude.com", @"anthropic.com"]) {
        if ([host isEqualToString:domain] || [host hasSuffix:[@"." stringByAppendingString:domain]]) return YES;
    }
    return NO;
}

// style-fix.js, preceded by the host object it expects, only on Claude's sites and the added ones.
static NSString *ScriptSource(void) {
    if (!scriptSource) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:Sites() options:0 error:nil];
        NSString *sites = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"[]";
        NSString *styleFix = [NSString stringWithUTF8String:kStyleFixJS];
        NSString *host = [NSString stringWithFormat:
            @"(function () {\n"
            @"  var handlers = window.webkit && window.webkit.messageHandlers;\n"
            @"  var native = handlers && handlers.%@;\n"
            @"  window.__claudeStyleFixHost = {\n"
            @"    fetchText: function (url) {\n"
            @"      if (!native) return Promise.reject(new Error(\"The tweak isn't listening\"));\n"
            @"      return native.postMessage({ url: url, userAgent: navigator.userAgent });\n"
            @"    },\n"
            @"    report: function (message) {\n"
            @"      if (message && message.failed) console.warn(\"[Claude iOS 17 Fix]\", message.failed, message.error);\n"
            @"    }\n"
            @"  };\n"
            @"})();\n", kMessageHandlerName];
        // Runs in every frame of a page whose top-level site is Claude's or an added one (the frame's own
        // site can be another), the same pages where the rule lists block the style sheets (if-domain).
        scriptSource = [NSString stringWithFormat:
            @"%@\n(function () {\n"
            @"var top = location.ancestorOrigins && location.ancestorOrigins.length"
            @" ? location.ancestorOrigins[location.ancestorOrigins.length - 1] : location.href;\n"
            @"var name = \"\";\n"
            @"try { var url = new URL(top); if (/^https?:$/.test(url.protocol)) name = url.hostname; } catch (e) {}\n"
            @"var claude = top.indexOf(\"https:\") === 0 && /(^|\\.)(claude\\.ai|claude\\.com|anthropic\\.com)$/i.test(name);\n"
            @"var listed = %@.some(function (site) { return name === site || name.endsWith(\".\" + site); });\n"
            @"if (!claude && !listed) return;\n"
            @"%@\n"
            @"window.__claudeStyleFixHost.allSites = listed;\n"
            @"%@\n"
            @"})();\n",
            kScriptMarker, sites, host, styleFix];
    }
    return scriptSource;
}

static WKUserScript *MakeUserScript(void) {
    return [[WKUserScript alloc] initWithSource:ScriptSource()
                                  injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                               forMainFrameOnly:NO];
}

// Blocks style sheets from Claude's servers, only on pages from Claude's sites (if-domain is the
// page's domain). Matches StyleFixRules in the app.
static NSString *RuleListJSON(void) {
    NSMutableArray *rules = [NSMutableArray array];
    for (NSString *pattern in @[@"claude\\.ai", @"claude\\.com", @"anthropic\\.com"]) {
        [rules addObject:@{
            @"trigger": @{
                @"url-filter": [NSString stringWithFormat:@"^https?://([^/:]+\\.)?%@[:/]", pattern],
                @"resource-type": @[@"style-sheet"],
                @"if-domain": @[@"*claude.ai", @"*claude.com", @"*anthropic.com"],
            },
            @"action": @{@"type": @"block"},
        }];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:rules options:0 error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

static NSString *SitesRuleListJSON(NSArray<NSString *> *sites) {
    NSMutableArray *domains = [NSMutableArray array];
    for (NSString *site in sites) [domains addObject:[@"*" stringByAppendingString:site]];
    NSArray *rules = @[@{
        @"trigger": @{@"url-filter": @"^https://", @"resource-type": @[@"style-sheet"], @"if-domain": domains},
        @"action": @{@"type": @"block"},
    }];
    NSData *data = [NSJSONSerialization dataWithJSONObject:rules options:0 error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

#pragma mark - Downloading style sheets the page can't read

// shortcut: no cookies, so a site that only serves its CSS to signed-in visitors stays unstyled.
static void FetchPublicStyleSheet(NSURL *url, void (^replyHandler)(id, NSString *)) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        configuration.HTTPShouldSetCookies = NO;
        configuration.HTTPCookieStorage = nil;
        configuration.URLCredentialStorage = nil;
        session = [NSURLSession sessionWithConfiguration:configuration];
    });
    [[session dataTaskWithRequest:[NSURLRequest requestWithURL:url cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:30]
                completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
        BOOL css = http.statusCode >= 200 && http.statusCode < 300
            && [http.MIMEType.lowercaseString isEqualToString:@"text/css"]
            && [http.URL.scheme.lowercaseString isEqualToString:@"https"];
        NSString *text = nil;
        if (css && data) {
            text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
                ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            replyHandler(text, text ? nil : error.localizedDescription ?: @"Not a public style sheet");
        });
    }] resume];
}

// When the page isn't allowed to read a style sheet (no CORS headers), style-fix.js asks here.
// Claude's pages get .css files from Claude's domains, with the page's cookies and user agent. Added
// sites get public style sheets only: no cookies, and the answer must be text/css.
@interface ClaudeWebStyleSheetFetcher : NSObject <WKScriptMessageHandlerWithReply>
@end

@implementation ClaudeWebStyleSheetFetcher

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message
                 replyHandler:(void (^)(id reply, NSString *errorMessage))replyHandler {
    NSDictionary *body = [message.body isKindOfClass:NSDictionary.class] ? message.body : nil;
    NSString *address = [body[@"url"] isKindOfClass:NSString.class] ? body[@"url"] : nil;
    NSURL *url = address ? [NSURL URLWithString:address] : nil;
    // Every page in Safari can send this, and the request carries Claude's cookies: answer only
    // Claude's own pages, and only for style sheets, so no other site can read the API through it.
    NSString *frameHost = message.frameInfo.securityOrigin.host;
    BOOL https = [url.scheme.lowercaseString isEqualToString:@"https"];
    BOOL claude = https && IsClaudeHost(url.host) && IsClaudeHost(frameHost)
        && [url.path.lowercaseString hasSuffix:@".css"];
    if (!claude) {
        // Frames from other hosts on an added page have their sheets blocked too.
        if (https && (IsListedHost(frameHost) || IsListedHost(message.webView.URL.host))) {
            FetchPublicStyleSheet(url, replyHandler);
        } else {
            replyHandler(nil, @"This page can't have that style sheet fetched");
        }
        return;
    }
    NSString *userAgent = [body[@"userAgent"] isKindOfClass:NSString.class] ? body[@"userAgent"] : nil;
    NSString *host = url.host.lowercaseString;

    WKHTTPCookieStore *cookieStore = message.webView.configuration.websiteDataStore.httpCookieStore;
    void (^fetch)(NSArray<NSHTTPCookie *> *) = ^(NSArray<NSHTTPCookie *> *cookies) {
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                               cachePolicy:NSURLRequestUseProtocolCachePolicy
                                                           timeoutInterval:30];
        [request setValue:@"text/css,*/*;q=0.1" forHTTPHeaderField:@"Accept"];
        if (userAgent.length) [request setValue:userAgent forHTTPHeaderField:@"User-Agent"];
        NSMutableArray<NSHTTPCookie *> *matching = [NSMutableArray array];
        for (NSHTTPCookie *cookie in cookies) {
            NSString *domain = cookie.domain.lowercaseString;
            if ([domain hasPrefix:@"."]) domain = [domain substringFromIndex:1];
            if ([host isEqualToString:domain] || [host hasSuffix:[@"." stringByAppendingString:domain]]) {
                [matching addObject:cookie];
            }
        }
        [[NSHTTPCookie requestHeaderFieldsWithCookies:matching] enumerateKeysAndObjectsUsingBlock:^(NSString *field, NSString *value, BOOL *stop) {
            [request setValue:value forHTTPHeaderField:field];
        }];

        [[NSURLSession.sharedSession dataTaskWithRequest:request
                                       completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (text && status >= 200 && status < 300) {
                    replyHandler(text, nil);
                } else {
                    replyHandler(nil, error.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)status]);
                }
            });
        }] resume];
    };

    if (cookieStore) {
        [cookieStore getAllCookies:fetch];
    } else {
        fetch(@[]);
    }
}

@end

#pragma mark - Setting up Safari's web views

static void AddMessageHandler(WKUserContentController *controller) {
    @try {
        [controller addScriptMessageHandlerWithReply:styleSheetFetcher contentWorld:WKContentWorld.pageWorld name:kMessageHandlerName];
    } @catch (NSException *exception) {
        // Already there: WebKit throws rather than adding a second handler with the same name.
    }
}

static void CompileRuleList(void) {
    if (ruleList || compilingRuleList) return;
    NSString *json = RuleListJSON();
    if (!json) return;
    compilingRuleList = YES;
    [WKContentRuleListStore.defaultStore compileContentRuleListForIdentifier:kRuleListIdentifier
                                                       encodedContentRuleList:json
                                                            completionHandler:^(WKContentRuleList *list, NSError *error) {
        compilingRuleList = NO;
        if (!list) {
            NSLog(@"%@ Couldn't compile the style sheet rules: %@", kLogPrefix, error);
            return;
        }
        ruleList = list;
        for (WKUserContentController *controller in configuredControllers) {
            [controller addContentRuleList:list];
        }
    }];
}

static void CompileSitesRuleList(void) {
    NSArray<NSString *> *sites = Sites();
    for (WKUserContentController *controller in configuredControllers) {
        if (sitesRuleList) [controller removeContentRuleList:sitesRuleList];
    }
    sitesRuleList = nil;
    NSLog(@"%@ %lu added sites", kLogPrefix, (unsigned long)sites.count);
    NSString *json = sites.count ? SitesRuleListJSON(sites) : nil;
    if (!json) return;
    [WKContentRuleListStore.defaultStore compileContentRuleListForIdentifier:kSitesRuleListIdentifier
                                                       encodedContentRuleList:json
                                                            completionHandler:^(WKContentRuleList *list, NSError *error) {
        if (!list) {
            NSLog(@"%@ Couldn't compile the added sites' rules: %@", kLogPrefix, error);
            return;
        }
        if (![Sites() isEqualToArray:sites]) return;  // changed meanwhile; that compile wins
        sitesRuleList = list;
        for (WKUserContentController *controller in configuredControllers) {
            [controller addContentRuleList:list];
        }
    }];
}

static void SetUpController(WKUserContentController *controller) {
    if (!controller || [configuredControllers containsObject:controller]) return;
    [configuredControllers addObject:controller];
    [controller addUserScript:MakeUserScript()];
    AddMessageHandler(controller);
    if (ruleList) {
        [controller addContentRuleList:ruleList];
    } else {
        CompileRuleList();  // added to this controller too when it's ready
    }
    if (sitesRuleList) [controller addContentRuleList:sitesRuleList];
}

#pragma mark - Shake to change the list

// Swaps our script for one with the new list, keeping the scripts Safari added itself.
static void SaveSites(NSArray<NSString *> *sites) {
    [NSUserDefaults.standardUserDefaults setObject:sites forKey:kSitesKey];
    scriptSource = nil;
    for (WKUserContentController *controller in configuredControllers.allObjects) {
        NSArray<WKUserScript *> *scripts = [controller.userScripts copy];
        [configuredControllers removeObject:controller];  // so the hook below doesn't add ours back
        [controller removeAllUserScripts];
        for (WKUserScript *script in scripts) {
            if (![script.source hasPrefix:kScriptMarker]) [controller addUserScript:script];
        }
        [controller addUserScript:MakeUserScript()];
        [configuredControllers addObject:controller];
    }
    CompileSitesRuleList();
}

// The web view on screen, to offer its site.
static WKWebView *VisibleWebView(UIView *view) {
    if (view.hidden || view.alpha < 0.01) return nil;
    if ([view isKindOfClass:WKWebView.class]) return view.window ? (WKWebView *)view : nil;
    for (UIView *subview in view.subviews.reverseObjectEnumerator) {
        WKWebView *found = VisibleWebView(subview);
        if (found) return found;
    }
    return nil;
}

static void ShowSites(UIWindow *window) {
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    if (!top || [top isKindOfClass:UIAlertController.class]) return;
    NSString *current = CleanSite(VisibleWebView(window).URL.host ?: @"");

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"iOS 17 Fix"
        message:@"Add a site that crashes or looks broken. Reload the page after a change."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"example.com";
        field.text = current;
        field.keyboardType = UIKeyboardTypeURL;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Add site" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *site = CleanSite(weakAlert.textFields.firstObject.text);
        if (site && !IsClaudeHost(site) && ![Sites() containsObject:site]) SaveSites([Sites() arrayByAddingObject:site]);
    }]];
    for (NSString *site in Sites()) {
        [alert addAction:[UIAlertAction actionWithTitle:[@"Remove " stringByAppendingString:site]
            style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            NSMutableArray *sites = [Sites() mutableCopy];
            [sites removeObject:site];
            SaveSites(sites);
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:alert animated:YES completion:nil];
}

%hook UIWindow

- (void)motionEnded:(UIEventSubtype)motion withEvent:(UIEvent *)event {
    if (motion == UIEventSubtypeMotionShake && self.isKeyWindow) {
        ShowSites(self);
        return;
    }
    %orig;
}

%end

%hook WKWebView

- (instancetype)initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)configuration {
    SetUpController(configuration.userContentController);
    return %orig;
}

%end

// If Safari clears a controller's scripts, rules or handlers, put the fix's own back.
%hook WKUserContentController

- (void)removeAllUserScripts {
    %orig;
    if ([configuredControllers containsObject:self]) [self addUserScript:MakeUserScript()];
}

- (void)removeAllContentRuleLists {
    %orig;
    if (ruleList && [configuredControllers containsObject:self]) [self addContentRuleList:ruleList];
    if (sitesRuleList && [configuredControllers containsObject:self]) [self addContentRuleList:sitesRuleList];
}

- (void)removeAllScriptMessageHandlers {
    %orig;
    if ([configuredControllers containsObject:self]) AddMessageHandler(self);
}

%end

%ctor {
    configuredControllers = [NSHashTable weakObjectsHashTable];
    styleSheetFetcher = [ClaudeWebStyleSheetFetcher new];
    // Compile early, so the rules are usually ready before Safari restores its tabs.
    dispatch_async(dispatch_get_main_queue(), ^{
        CompileRuleList();
        CompileSitesRuleList();
    });
    NSLog(@"%@ Loaded into %@", kLogPrefix, NSBundle.mainBundle.bundleIdentifier);
}
