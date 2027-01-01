// RemotePrint Share Extension — 从钉钉/微信/文件等 App 的分享面板选「远程打印」，
// 直接读文件并上传给家里的打印服务，不用先存到本地再上传。
// v1.8.3

#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <QuartzCore/QuartzCore.h>

static NSString * const RPShareSuite = @"group.com.doubao.remoteprint";
static NSString * const RPDefaultServer = @"http://[2408:8270:477:f654:528b:3141:772:9f4d]:8123/d43e733e2d14e2f7";
static NSString * const RPToken = @"d43e733e2d14e2f7";

#pragma mark - 读取主 App 保存的设置

static NSDictionary *FindMainAppShareSettings(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *base = @"/var/mobile/Containers/Data/Application";
    NSArray<NSString *> *dirs = [fm contentsOfDirectoryAtPath:base error:nil];
    // 1) 主 App 写在 Documents/rp_share_settings.json 里的那份（巨魔环境兜底）
    //    多个容器时取修改时间最新的那份，避免拿到旧版本残留的设置
    NSDictionary *best = nil;
    NSDate *bestDate = nil;
    for (NSString *d in dirs) {
        NSString *path = [[base stringByAppendingPathComponent:d]
                          stringByAppendingPathComponent:@"Documents/rp_share_settings.json"];
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        NSDate *mt = attrs[NSFileModificationDate];
        NSData *jd = [NSData dataWithContentsOfFile:path];
        if (jd.length == 0) continue;
        id obj = [NSJSONSerialization JSONObjectWithData:jd options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        if (!best || (mt && (!bestDate || [mt compare:bestDate] == NSOrderedDescending))) {
            best = obj;
            bestDate = mt;
        }
    }
    if (best) return best;
    // 2) 主 App 自己的 NSUserDefaults 文件（com.doubao.remoteprint.plist）
    for (NSString *d in dirs) {
        NSString *path = [[base stringByAppendingPathComponent:d]
                          stringByAppendingPathComponent:@"Library/Preferences/com.doubao.remoteprint.plist"];
        NSDictionary *pl = [NSDictionary dictionaryWithContentsOfFile:path];
        if (pl[@"server_url"] != nil) return pl;
    }
    return nil;
}

static NSString *NormalizeServer(NSString *s) {
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    if (s.length > 0 && ![s hasPrefix:@"http://"] && ![s hasPrefix:@"https://"]) {
        s = [@"http://" stringByAppendingString:s];
    }
    return s.length ? s : RPDefaultServer;
}

#pragma mark - ShareViewController

@interface ShareViewController : UIViewController
@property (nonatomic, strong) NSItemProvider *provider;
@property (nonatomic, strong) NSData *fileData;
@property (nonatomic, strong) NSString *fileName;
@property (nonatomic, strong) NSString *typeIdentifier;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *optionsLabel;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UIButton *retryButton;
@property (nonatomic, strong) UIButton *doneButton;
@property (nonatomic, strong) UIButton *cancelButton;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, strong) NSURLSessionDataTask *uploadTask;
@property (nonatomic, strong) NSURLSession *uploadSession;
@end

@implementation ShareViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.preferredContentSize = CGSizeMake(0, 440);
    [self buildUI];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!self.started) {
        self.started = YES;
        [self beginWithInput];
    }
}

- (void)buildUI {
    UIView *root = self.view;

    // 顶部：取消 + 标题
    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancel setTitle:@"取消" forState:UIControlStateNormal];
    cancel.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    [cancel setTitleColor:[UIColor colorWithRed:0.08 green:0.40 blue:0.95 alpha:1.0] forState:UIControlStateNormal];
    [cancel addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];
    cancel.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:cancel];
    self.cancelButton = cancel;

    UILabel *title = [[UILabel alloc] init];
    title.text = @"远程打印";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    title.textColor = [UIColor colorWithRed:0.07 green:0.10 blue:0.20 alpha:1.0];
    title.textAlignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:title];

    // 卡片
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    card.layer.cornerRadius = 20;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:card];

    UIView *iconWrap = [[UIView alloc] init];
    iconWrap.backgroundColor = [UIColor colorWithRed:0.08 green:0.40 blue:0.95 alpha:0.10];
    iconWrap.layer.cornerRadius = 26;
    iconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:iconWrap];

    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"printer.fill"]];
    icon.tintColor = [UIColor colorWithRed:0.08 green:0.40 blue:0.95 alpha:1.0];
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    [iconWrap addSubview:icon];

    UILabel *name = [[UILabel alloc] init];
    name.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    name.textColor = [UIColor colorWithRed:0.13 green:0.17 blue:0.28 alpha:1.0];
    name.numberOfLines = 2;
    name.textAlignment = NSTextAlignmentCenter;
    name.text = @"正在读取文件…";
    name.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:name];
    self.nameLabel = name;

    UILabel *status = [[UILabel alloc] init];
    status.font = [UIFont systemFontOfSize:14];
    status.textColor = [UIColor colorWithRed:0.32 green:0.37 blue:0.48 alpha:0.95];
    status.numberOfLines = 0;
    status.textAlignment = NSTextAlignmentCenter;
    status.text = @"正在准备…";
    status.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:status];
    self.statusLabel = status;

    UIActivityIndicatorView *sp = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    sp.color = [UIColor colorWithRed:0.08 green:0.40 blue:0.95 alpha:1.0];
    sp.translatesAutoresizingMaskIntoConstraints = NO;
    [sp startAnimating];
    [card addSubview:sp];
    self.spinner = sp;

    UILabel *opts = [[UILabel alloc] init];
    opts.font = [UIFont systemFontOfSize:12];
    opts.textColor = [UIColor colorWithRed:0.42 green:0.47 blue:0.57 alpha:0.9];
    opts.numberOfLines = 0;
    opts.textAlignment = NSTextAlignmentCenter;
    opts.text = @"";
    opts.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:opts];
    self.optionsLabel = opts;

    UIButton *retry = [UIButton buttonWithType:UIButtonTypeSystem];
    [retry setTitle:@"重试" forState:UIControlStateNormal];
    [retry setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    retry.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    retry.backgroundColor = [UIColor colorWithRed:0.08 green:0.40 blue:0.95 alpha:1.0];
    retry.layer.cornerRadius = 14;
    retry.layer.cornerCurve = kCACornerCurveContinuous;
    [retry addTarget:self action:@selector(onRetry) forControlEvents:UIControlEventTouchUpInside];
    retry.translatesAutoresizingMaskIntoConstraints = NO;
    retry.hidden = YES;
    [retry.heightAnchor constraintEqualToConstant:46].active = YES;
    self.retryButton = retry;

    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    [done setTitle:@"完成" forState:UIControlStateNormal];
    [done setTitleColor:[UIColor colorWithRed:0.08 green:0.40 blue:0.95 alpha:1.0] forState:UIControlStateNormal];
    done.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    done.backgroundColor = [UIColor colorWithRed:0.08 green:0.40 blue:0.95 alpha:0.10];
    done.layer.cornerRadius = 14;
    done.layer.cornerCurve = kCACornerCurveContinuous;
    [done addTarget:self action:@selector(onDone) forControlEvents:UIControlEventTouchUpInside];
    done.translatesAutoresizingMaskIntoConstraints = NO;
    [done.heightAnchor constraintEqualToConstant:46].active = YES;
    self.doneButton = done;

    UIStackView *btnRow = [[UIStackView alloc] initWithArrangedSubviews:@[retry, done]];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 10;
    btnRow.distribution = UIStackViewDistributionFillEqually;
    btnRow.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:btnRow];

    UILayoutGuide *safe = root.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [cancel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:14],
        [cancel.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [cancel.heightAnchor constraintEqualToConstant:32],

        [title.centerYAnchor constraintEqualToAnchor:cancel.centerYAnchor],
        [title.centerXAnchor constraintEqualToAnchor:root.centerXAnchor],

        [card.topAnchor constraintEqualToAnchor:cancel.bottomAnchor constant:10],
        [card.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [card.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-16],

        [iconWrap.topAnchor constraintEqualToAnchor:card.topAnchor constant:22],
        [iconWrap.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [iconWrap.widthAnchor constraintEqualToConstant:52],
        [iconWrap.heightAnchor constraintEqualToConstant:52],
        [icon.topAnchor constraintEqualToAnchor:iconWrap.topAnchor constant:12],
        [icon.bottomAnchor constraintEqualToAnchor:iconWrap.bottomAnchor constant:-12],
        [icon.leadingAnchor constraintEqualToAnchor:iconWrap.leadingAnchor constant:12],
        [icon.trailingAnchor constraintEqualToAnchor:iconWrap.trailingAnchor constant:-12],

        [name.topAnchor constraintEqualToAnchor:iconWrap.bottomAnchor constant:14],
        [name.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [name.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],

        [sp.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:14],
        [sp.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [sp.widthAnchor constraintEqualToConstant:22],
        [sp.heightAnchor constraintEqualToConstant:22],

        [status.topAnchor constraintEqualToAnchor:sp.bottomAnchor constant:10],
        [status.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [status.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],

        [opts.topAnchor constraintEqualToAnchor:status.bottomAnchor constant:8],
        [opts.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [opts.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],

        [btnRow.topAnchor constraintEqualToAnchor:opts.bottomAnchor constant:16],
        [btnRow.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [btnRow.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [btnRow.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20],
    ]];
}

#pragma mark - 设置

- (NSDictionary *)readSettings {
    NSString *server = nil;
    NSInteger color = 0, sides = 0, copies = 1;
    NSUserDefaults *g = [[NSUserDefaults alloc] initWithSuiteName:RPShareSuite];
    if (g) {
        NSString *s = [g stringForKey:@"server_url"];
        if (s.length) server = s;
        if ([g objectForKey:@"opt_color"]) color = [g integerForKey:@"opt_color"];
        if ([g objectForKey:@"opt_sides"]) sides = [g integerForKey:@"opt_sides"];
        if ([g objectForKey:@"opt_copies"]) copies = [g integerForKey:@"opt_copies"];
    }
    if (server.length == 0) {
        NSDictionary *d = FindMainAppShareSettings();
        if (d) {
            id s = d[@"server_url"];
            if ([s isKindOfClass:[NSString class]] && [(NSString *)s length]) server = s;
            id c = d[@"opt_color"]; if (c != nil) color = [c integerValue];
            id sd = d[@"opt_sides"]; if (sd != nil) sides = [sd integerValue];
            id cp = d[@"opt_copies"]; if (cp != nil) copies = [cp integerValue];
        }
    }
    if (server.length == 0) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSString *s = [ud stringForKey:@"share_server_url"];
        if (s.length) server = s;
    }
    if (copies < 1) copies = 1;
    if (copies > 5) copies = 5;
    // 旧版保存的地址没有口令（或者不是当前口令），作废，改用带口令的默认地址
    if (server.length && [server rangeOfString:RPToken].location == NSNotFound) server = nil;
    return @{
        @"server": NormalizeServer(server ?: RPDefaultServer),
        @"color": color == 1 ? @"bw" : @"color",
        @"sides": sides == 1 ? @"two" : @"one",
        @"copies": @(copies),
        @"colorIdx": @(color),
        @"sidesIdx": @(sides),
    };
}

#pragma mark - 拿附件

- (void)setStatus:(NSString *)text color:(UIColor *)color {
    self.statusLabel.text = text ?: @"";
    self.statusLabel.textColor = color ?: [UIColor colorWithRed:0.32 green:0.37 blue:0.48 alpha:0.95];
}

- (void)beginWithInput {
    NSExtensionItem *item = self.extensionContext.inputItems.firstObject;
    NSItemProvider *p = item.attachments.firstObject;
    if (!p) {
        [self failWithMessage:@"没收到文件。请在钉钉里打开文件后，点右上角分享 → 选择「远程打印」，或者点「用其他应用打开」选「远程打印」。"];
        return;
    }
    self.provider = p;

    // 选一个最具体的类型
    NSArray<NSString *> *order = @[
        @"com.adobe.pdf",
        @"org.openxmlformats.wordprocessingml.document",
        @"com.microsoft.word.doc",
        @"public.rtf",
        @"public.image",
        @"public.plain-text",
        @"public.data",
    ];
    NSString *uti = nil;
    for (NSString *t in order) {
        if ([p hasItemConformingToTypeIdentifier:t]) { uti = t; break; }
    }
    if (!uti && ([p hasItemConformingToTypeIdentifier:@"public.file-url"] ||
                 [p hasItemConformingToTypeIdentifier:@"public.url"])) {
        // 可能是文件 URL（也可能是网页链接，后面会判断）
        uti = [p hasItemConformingToTypeIdentifier:@"public.file-url"] ? @"public.file-url" : @"public.url";
    }
    if (!uti) {
        [self failWithMessage:@"这个内容不支持直接打印（只支持 PDF、图片、Word doc/docx、txt、rtf 文件）。"];
        return;
    }
    self.typeIdentifier = uti;
    NSString *display = p.suggestedName.length ? p.suggestedName.lastPathComponent : @"文件";
    self.nameLabel.text = [NSString stringWithFormat:@"「%@」", display];

    NSDictionary *cfg = [self readSettings];
    NSString *host = cfg[@"server"];
    host = [host stringByReplacingOccurrencesOfString:@"https://" withString:@""];
    host = [host stringByReplacingOccurrencesOfString:@"http://" withString:@""];
    NSRange hostSlash = [host rangeOfString:@"/"];
    if (hostSlash.location != NSNotFound) host = [host substringToIndex:hostSlash.location];
    if (host.length > 24) host = @"外网地址";
    BOOL bw = [cfg[@"color"] isEqualToString:@"bw"];
    BOOL duplex = [cfg[@"sides"] isEqualToString:@"two"];
    self.optionsLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@ 份 → %@",
                              bw ? @"黑白" : @"彩色",
                              duplex ? @"双面（自动）" : @"单面",
                              cfg[@"copies"], host];

    [self setStatus:@"正在读取文件…" color:nil];
    [self.spinner startAnimating];

    // 先试 loadFileRepresentation（最省内存，多数 App 支持）
    __weak ShareViewController *ws = self;
    [p loadFileRepresentationForTypeIdentifier:uti completionHandler:^(NSURL *fileURL, NSError *error) {
        NSData *data = nil;
        NSString *name = nil;
        if (fileURL) {
            BOOL scoped = [fileURL startAccessingSecurityScopedResource];
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:fileURL.path error:nil];
            unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
            if ([ws sizeExceedsUploadLimit:size]) {
                if (scoped) [fileURL stopAccessingSecurityScopedResource];
                dispatch_async(dispatch_get_main_queue(), ^{
                    [ws failWithMessage:[ws uploadTooBigMessage]];
                });
                return;
            }
            data = [NSData dataWithContentsOfURL:fileURL options:0 error:nil];
            if (scoped) [fileURL stopAccessingSecurityScopedResource];
            name = fileURL.lastPathComponent;
        }
        if (data.length > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ [ws didLoadData:data name:name]; });
        } else {
            [ws loadByDataRepresentation:p uti:uti];
        }
    }];
}

- (void)loadByDataRepresentation:(NSItemProvider *)p uti:(NSString *)uti {
    __weak ShareViewController *ws = self;
    [p loadDataRepresentationForTypeIdentifier:uti completionHandler:^(NSData *data, NSError *error) {
        if (data.length > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ [ws didLoadData:data name:nil]; });
        } else {
            [ws loadByItem:p uti:uti];
        }
    }];
}

- (void)loadByItem:(NSItemProvider *)p uti:(NSString *)uti {
    __weak ShareViewController *ws = self;
    [p loadItemForTypeIdentifier:uti options:nil completionHandler:^(id<NSSecureCoding> item, NSError *error) {
        NSData *data = nil;
        NSString *name = nil;
        id obj = (id)item;
        if ([obj isKindOfClass:[NSURL class]]) {
            NSURL *u = (NSURL *)obj;
            if (u.isFileURL) {
                BOOL scoped = [u startAccessingSecurityScopedResource];
                NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:u.path error:nil];
                unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
                if ([ws sizeExceedsUploadLimit:size]) {
                    if (scoped) [u stopAccessingSecurityScopedResource];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [ws failWithMessage:[ws uploadTooBigMessage]];
                    });
                    return;
                }
                data = [NSData dataWithContentsOfURL:u options:0 error:nil];
                if (scoped) [u stopAccessingSecurityScopedResource];
                name = u.lastPathComponent;
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [ws failWithMessage:@"这是网页链接，不是文件。请在钉钉里点右上角分享 → 用其他应用打开，或者先把文件分享到「远程打印」。"];
                });
                return;
            }
        } else if ([obj isKindOfClass:[NSData class]]) {
            data = (NSData *)obj;
        } else if ([obj isKindOfClass:[UIImage class]]) {
            data = UIImageJPEGRepresentation((UIImage *)obj, 0.95);
            name = @"图片.jpg";
        } else if ([obj isKindOfClass:[NSString class]]) {
            data = [(NSString *)obj dataUsingEncoding:NSUTF8StringEncoding];
            name = @"文字.txt";
        }
        if (data.length > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ [ws didLoadData:data name:name]; });
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [ws failWithMessage:@"这个 App 没把文件内容交给分享扩展，可以试试在钉钉里点「用其他应用打开 → 远程打印」。"];
            });
        }
    }];
}

- (NSString *)extensionForUTI:(NSString *)uti {
    if (@available(iOS 14.0, *)) {
        UTType *t = [UTType typeWithIdentifier:uti];
        if (t.preferredFilenameExtension.length) return t.preferredFilenameExtension;
    }
    NSDictionary *map = @{
        @"com.adobe.pdf": @"pdf",
        @"org.openxmlformats.wordprocessingml.document": @"docx",
        @"com.microsoft.word.doc": @"doc",
        @"public.rtf": @"rtf",
        @"public.jpeg": @"jpg",
        @"public.png": @"png",
        @"public.heic": @"heic",
        @"public.tiff": @"tiff",
        @"public.plain-text": @"txt",
    };
    return map[uti];
}

#pragma mark - 大文件保护

- (BOOL)sizeExceedsUploadLimit:(unsigned long long)bytes {
    return bytes > (50ull * 1024ull * 1024ull);
}

- (NSString *)uploadTooBigMessage {
    return @"这个文件太大了（超过 50MB），分享扩展容易闪退。请改用「远程打印」App 里的打印。";
}

- (void)didLoadData:(NSData *)data name:(NSString *)name {
    if (self.finished || self.cancelled) return;
    if (data.length == 0) {
        [self failWithMessage:@"读不到这个文件，换一种方式打开试试。"];
        return;
    }
    if ([self sizeExceedsUploadLimit:data.length]) {
        [self failWithMessage:[self uploadTooBigMessage]];
        return;
    }
    // 文件名：优先带扩展名的 suggestedName，其次临时文件名，最后按类型补扩展名
    NSString *finalName = nil;
    NSString *sug = self.provider.suggestedName.lastPathComponent;
    if (sug.length && sug.pathExtension.length > 0) {
        finalName = sug;
    } else if (name.length && name.pathExtension.length > 0) {
        finalName = name.lastPathComponent;
    } else {
        NSString *base = sug.length ? sug : (name.length ? name.lastPathComponent : @"文件");
        NSString *ext = [self extensionForUTI:self.typeIdentifier];
        finalName = ext.length ? [base stringByAppendingPathExtension:ext] : base;
    }
    self.fileName = finalName;
    self.fileData = data;
    self.nameLabel.text = [NSString stringWithFormat:@"「%@」", finalName];
    [self startUpload];
}

#pragma mark - 上传打印

- (void)startUpload {
    if (self.finished || self.cancelled || self.busy || self.fileData.length == 0) return;
    self.busy = YES;
    self.retryButton.hidden = YES;
    self.doneButton.hidden = YES;

    NSDictionary *cfg = [self readSettings];
    NSString *base = cfg[@"server"];
    NSString *color = cfg[@"color"];
    NSString *sides = cfg[@"sides"];
    NSInteger copies = [cfg[@"copies"] integerValue];
    NSData *data = self.fileData;
    NSString *filename = self.fileName ?: @"文件";

    NSString *shown = [base stringByReplacingOccurrencesOfString:@"https://" withString:@""];
    shown = [shown stringByReplacingOccurrencesOfString:@"http://" withString:@""];
    NSRange shownSlash = [shown rangeOfString:@"/"];
    if (shownSlash.location != NSNotFound) shown = [shown substringToIndex:shownSlash.location];
    if (shown.length > 24) shown = @"外网地址";
    [self setStatus:[NSString stringWithFormat:@"正在发送给家里电脑（%@）…", shown] color:nil];
    [self.spinner startAnimating];

    __weak ShareViewController *ws = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *boundary = @"----RemotePrintBoundary7d3f9a";
        NSMutableData *body = [NSMutableData dataWithCapacity:data.length + 512];
        NSString *head = [NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"file\"; filename=\"%@\"\r\nContent-Type: application/octet-stream\r\n\r\n", boundary, filename];
        [body appendData:[head dataUsingEncoding:NSUTF8StringEncoding]];
        [body appendData:data];
        [body appendData:[[NSString stringWithFormat:@"\r\n--%@--\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];

        NSString *qs = [NSString stringWithFormat:@"?color=%@&sides=%@&copies=%d", color, sides, (int)copies];
        NSString *urlStr = [NSString stringWithFormat:@"%@/print_file%@", base, qs];
        NSURL *url = [NSURL URLWithString:urlStr];
        if (!url) {
            dispatch_async(dispatch_get_main_queue(), ^{ [ws failWithMessage:@"家里电脑的地址不对，请先在「远程打印」App 里填好地址并测试连接。"]; });
            return;
        }
        NSURLSessionConfiguration *sc = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        sc.timeoutIntervalForRequest = 240;
        sc.timeoutIntervalForResource = 300;
        sc.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        NSURLSession *sess = [NSURLSession sessionWithConfiguration:sc];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = @"POST";
        [req setValue:[NSString stringWithFormat:@"multipart/form-data; boundary=%@", boundary] forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = body;
        NSURLSessionDataTask *task = [sess dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *resp, NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [sess finishTasksAndInvalidate];
                ShareViewController *ss = ws;
                if (!ss) return;
                ss.uploadTask = nil;
                ss.uploadSession = nil;
                if (err && err.code == NSURLErrorCancelled) return;   // 用户自己点的取消，不再报错
                if (ss.finished) return;
                ss.busy = NO;
                [ss handleResponse:d error:err];
            });
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            ShareViewController *ss = ws;
            if (!ss || ss.finished) { [task cancel]; return; }   // 还没发出去用户就点了取消
            ss.uploadSession = sess;
            ss.uploadTask = task;
        });
        [task resume];
    });
}

- (void)handleResponse:(NSData *)data error:(NSError *)err {
    if (err) {
        [self failWithMessage:[NSString stringWithFormat:@"发送失败：%@", err.localizedDescription ?: @"连不上家里电脑"]];
        return;
    }
    NSDictionary *obj = nil;
    if (data.length) {
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([parsed isKindOfClass:[NSDictionary class]]) obj = parsed;
    }
    NSString *txt = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    BOOL ok = obj ? [obj[@"ok"] boolValue] : (txt.length > 0 && ![txt containsString:@"\"ok\": false"] && ![txt containsString:@"\"ok\":false"]);
    if (!ok) {
        NSString *msg = obj[@"msg"] ?: txt ?: @"发送失败";
        [self failWithMessage:msg];
        return;
    }
    NSString *msg = obj[@"msg"] ?: @"已发送打印";
    NSString *jobID = [obj[@"job_id"] isKindOfClass:[NSString class]] ? obj[@"job_id"] : nil;
    [self.spinner stopAnimating];
    if (jobID.length > 0) {
        // v2.1 服务端：收到就先给回执，真正在排队 / 打印的是后台任务
        [self setStatus:@"已交给家里电脑，正在排队 / 打印…" color:[UIColor colorWithRed:0.05 green:0.47 blue:0.34 alpha:1.0]];
        self.optionsLabel.text = @"看进度或取消：回 App「远程打印」→「打印队列」";
    } else {
        [self setStatus:msg color:[UIColor colorWithRed:0.05 green:0.47 blue:0.34 alpha:1.0]];
        self.optionsLabel.text = @"正在返回，也可以点「完成」直接关闭";
    }
    self.doneButton.hidden = NO;
    self.retryButton.hidden = YES;
    // 成功后等一小会儿自动关闭，用户不用再点
    __weak ShareViewController *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [ws finish];
    });
}

- (void)failWithMessage:(NSString *)msg {
    self.busy = NO;
    [self.spinner stopAnimating];
    [self setStatus:msg color:[UIColor systemRedColor]];
    self.retryButton.hidden = (self.fileData.length == 0);
    self.doneButton.hidden = NO;
}

#pragma mark - 按钮

- (void)onRetry {
    [self startUpload];
}

- (void)onCancel {
    // 只要点了取消就置位：文件还在读取阶段时也要拦住，避免读完后照常上传
    self.cancelled = YES;
    // 还在发送中：先把上传任务停掉（家里电脑就不会收到半截文件），再关面板
    if (self.busy && self.uploadTask) {
        [self.uploadTask cancel];
        self.uploadTask = nil;
        self.busy = NO;
        [self.spinner stopAnimating];
    }
    [self finish];
}

- (void)onDone {
    [self finish];
}

- (void)finish {
    if (self.finished) return;
    self.finished = YES;
    [self.extensionContext completeRequestReturningItems:@[] completionHandler:nil];
}

@end