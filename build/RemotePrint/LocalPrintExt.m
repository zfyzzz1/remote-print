// LocalPrintExt.m — 分享面板里的「本地打印」（AirPrint）
// 在别的 App（WPS / 钉钉 / 文件 / 微信…）里点分享 → 「本地打印」，
// 直接弹出系统打印面板，打同一个 Wi-Fi 下的打印机（EPSON L4160），不跳进 App、不用家里电脑。
// v1.8.6

#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <QuartzCore/QuartzCore.h>

@interface LocalPrintViewController : UIViewController <UIPrintInteractionControllerDelegate>
@property (nonatomic, strong) NSItemProvider *provider;
@property (nonatomic, strong) NSString *typeIdentifier;
@property (nonatomic, strong) NSString *fileName;
@property (nonatomic, strong) NSData *fileData;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UIButton *retryButton;
@property (nonatomic, strong) UIButton *doneButton;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL presenting;
@property (nonatomic, assign) NSUInteger presentGeneration;
@property (nonatomic, assign) BOOL panelDidPresent;
@end

@implementation LocalPrintViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.preferredContentSize = CGSizeMake(0, 420);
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

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    [cancel setTitle:@"取消" forState:UIControlStateNormal];
    cancel.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    [cancel setTitleColor:[UIColor colorWithRed:0.08 green:0.40 blue:0.95 alpha:1.0] forState:UIControlStateNormal];
    [cancel addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];
    cancel.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:cancel];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"本地打印";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    title.textColor = [UIColor colorWithRed:0.07 green:0.10 blue:0.20 alpha:1.0];
    title.textAlignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:title];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    card.layer.cornerRadius = 20;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:card];

    UIView *iconWrap = [[UIView alloc] init];
    iconWrap.backgroundColor = [UIColor colorWithRed:0.05 green:0.47 blue:0.34 alpha:0.10];
    iconWrap.layer.cornerRadius = 26;
    iconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:iconWrap];

    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"wifi"]];
    icon.tintColor = [UIColor colorWithRed:0.05 green:0.47 blue:0.34 alpha:1.0];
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

    UIActivityIndicatorView *sp = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    sp.color = [UIColor colorWithRed:0.05 green:0.47 blue:0.34 alpha:1.0];
    sp.translatesAutoresizingMaskIntoConstraints = NO;
    [sp startAnimating];
    [card addSubview:sp];
    self.spinner = sp;

    UILabel *status = [[UILabel alloc] init];
    status.font = [UIFont systemFontOfSize:14];
    status.textColor = [UIColor colorWithRed:0.32 green:0.37 blue:0.48 alpha:0.95];
    status.numberOfLines = 0;
    status.textAlignment = NSTextAlignmentCenter;
    status.text = @"手机和打印机连同一个 Wi-Fi 时，点「打印」就能直接出纸（AirPrint）。";
    status.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:status];
    self.statusLabel = status;

    UIButton *retry = [UIButton buttonWithType:UIButtonTypeSystem];
    [retry setTitle:@"重新打印" forState:UIControlStateNormal];
    [retry setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    retry.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    retry.backgroundColor = [UIColor colorWithRed:0.05 green:0.47 blue:0.34 alpha:1.0];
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
    done.hidden = YES;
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

        [sp.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:12],
        [sp.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [sp.widthAnchor constraintEqualToConstant:22],
        [sp.heightAnchor constraintEqualToConstant:22],

        [status.topAnchor constraintEqualToAnchor:sp.bottomAnchor constant:8],
        [status.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [status.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],

        [btnRow.topAnchor constraintEqualToAnchor:status.bottomAnchor constant:16],
        [btnRow.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [btnRow.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [btnRow.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20],
    ]];
}

#pragma mark - 拿附件（和 ShareExt 一样的思路：文件 → 数据 → 数据兜底 → item 兜底）

- (void)beginWithInput {
    NSExtensionItem *item = self.extensionContext.inputItems.firstObject;
    NSItemProvider *p = item.attachments.firstObject;
    if (!p) {
        [self failWithMessage:@"没收到文件。请在 WPS / 钉钉里打开文件 → 分享 → 选「本地打印」。"];
        return;
    }
    self.provider = p;

    NSArray<NSString *> *order = @[
        @"com.adobe.pdf",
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
        uti = [p hasItemConformingToTypeIdentifier:@"public.file-url"] ? @"public.file-url" : @"public.url";
    }
    if (!uti) {
        [self failWithMessage:@"这个内容打印不了（本地打印支持 PDF、图片、txt 文本）。Word 请用分享列表里的「远程打印」。"];
        return;
    }
    self.typeIdentifier = uti;
    NSString *display = p.suggestedName.length ? p.suggestedName.lastPathComponent : @"文件";
    self.nameLabel.text = [NSString stringWithFormat:@"「%@」", display];

    __weak LocalPrintViewController *ws = self;
    [p loadFileRepresentationForTypeIdentifier:uti completionHandler:^(NSURL *fileURL, NSError *error) {
        NSData *data = nil; NSString *name = nil;
        if (fileURL) {
            BOOL scoped = [fileURL startAccessingSecurityScopedResource];
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:fileURL.path error:nil];
            unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
            if ([ws sizeExceedsLocalPrintLimit:size]) {
                if (scoped) [fileURL stopAccessingSecurityScopedResource];
                dispatch_async(dispatch_get_main_queue(), ^{
                    [ws failWithMessage:[ws localPrintTooBigMessage]];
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
    __weak LocalPrintViewController *ws = self;
    [p loadDataRepresentationForTypeIdentifier:uti completionHandler:^(NSData *data, NSError *error) {
        if (data.length > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ [ws didLoadData:data name:nil]; });
        } else {
            [ws loadByItem:p uti:uti];
        }
    }];
}

- (void)loadByItem:(NSItemProvider *)p uti:(NSString *)uti {
    __weak LocalPrintViewController *ws = self;
    [p loadItemForTypeIdentifier:uti options:nil completionHandler:^(id<NSSecureCoding> item, NSError *error) {
        NSData *data = nil; NSString *name = nil;
        id obj = (id)item;
        if ([obj isKindOfClass:[NSURL class]]) {
            NSURL *u = (NSURL *)obj;
            if (u.isFileURL) {
                BOOL scoped = [u startAccessingSecurityScopedResource];
                NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:u.path error:nil];
                unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
                if ([ws sizeExceedsLocalPrintLimit:size]) {
                    if (scoped) [u stopAccessingSecurityScopedResource];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [ws failWithMessage:[ws localPrintTooBigMessage]];
                    });
                    return;
                }
                data = [NSData dataWithContentsOfURL:u options:0 error:nil];
                if (scoped) [u stopAccessingSecurityScopedResource];
                name = u.lastPathComponent;
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [ws failWithMessage:@"这是网页链接，不是文件。请打开文件后再分享 →「本地打印」。"];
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
                [ws failWithMessage:@"这个 App 没把文件内容交出来，可以在 WPS 里先「导出为 PDF」再分享 →「本地打印」。"];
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
        @"public.jpeg": @"jpg",
        @"public.png": @"png",
        @"public.heic": @"heic",
        @"public.tiff": @"tiff",
        @"public.plain-text": @"txt",
    };
    return map[uti];
}

- (void)didLoadData:(NSData *)data name:(NSString *)name {
    if (data.length == 0) {
        [self failWithMessage:@"读不到这个文件，换一种方式打开试试。"];
        return;
    }
    if ([self sizeExceedsLocalPrintLimit:data.length]) {
        [self failWithMessage:[self localPrintTooBigMessage]];
        return;
    }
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
    [self presentPrintPanel];
}

#pragma mark - 弹系统打印面板

- (NSString *)escapedHTMLFromText:(NSString *)text {
    NSString *escaped = text;
    escaped = [escaped stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"\n" withString:@"<br/>"];
    return [NSString stringWithFormat:@"<meta charset='utf-8'><div style='font-size:16px; line-height:1.5;'>%@</div>", escaped];
}

- (void)presentPrintPanel {
    if (self.presenting || self.finished || self.fileData.length == 0) return;
    NSString *ext = self.fileName.pathExtension.lowercaseString;

    UIPrintInteractionController *pc = [UIPrintInteractionController sharedPrintController];
    if (!pc) { [self failWithMessage:@"这台手机不支持系统打印（AirPrint）。"]; return; }

    UIPrintInfo *info = [UIPrintInfo printInfo];
    info.jobName = self.fileName.length ? self.fileName : @"打印";
    info.outputType = UIPrintInfoOutputGeneral;
    pc.printInfo = info;

    if ([ext isEqualToString:@"pdf"]) {
        if (![UIPrintInteractionController canPrintData:self.fileData]) {
            [self failWithMessage:@"这个 PDF 打不了（文件可能损坏），可以点「重新打印」再试，或改用「远程打印」。"];
            return;
        }
        pc.printingItem = self.fileData;
    } else if ([ext isEqualToString:@"txt"]) {
        NSString *text = [[NSString alloc] initWithData:self.fileData encoding:NSUTF8StringEncoding];
        if (!text) text = [[NSString alloc] initWithData:self.fileData encoding:0x80000632]; // GBK/GB18030
        if (!text) text = [[NSString alloc] initWithData:self.fileData encoding:NSUnicodeStringEncoding];
        if (!text) { [self failWithMessage:@"这个文本文件读不出来（编码不认识）。"]; return; }
        UIMarkupTextPrintFormatter *fmt = [[UIMarkupTextPrintFormatter alloc] initWithMarkupText:[self escapedHTMLFromText:text]];
        fmt.perPageContentInsets = UIEdgeInsetsMake(36, 36, 36, 36);
        pc.printFormatter = fmt;
    } else {
        UIImage *img = [UIImage imageWithData:self.fileData];
        if (!img) {
            [self failWithMessage:@"AirPrint 打不了这种文件（Word / 表格等）。请改用分享列表里的「远程打印」，或先导出成 PDF 再来本地打印。"];
            return;
        }
        pc.printingItem = img;
    }

    self.retryButton.hidden = YES;
    [self.spinner startAnimating];
    [self setStatus:@"正在打开系统打印面板：选 EPSON L4160 → 点「打印」。双面要在面板里把「双面打印」开关打开的。" color:nil];
    self.presenting = YES;
    self.panelDidPresent = NO;
    NSUInteger gen = ++self.presentGeneration;
    __weak LocalPrintViewController *ws = self;
    UIView *anchor = self.view;
    pc.delegate = self;
    @try {
        BOOL ok = [pc presentFromRect:anchor.bounds
                              inView:anchor
                             animated:YES
                   completionHandler:^(UIPrintInteractionController *c, BOOL completed, NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                LocalPrintViewController *ss = ws;
                if (!ss || gen != ss.presentGeneration) return;
                ss.presenting = NO;
                [ss.spinner stopAnimating];
                if (completed) {
                    [ss setStatus:@"已经交给打印机了，正在打…" color:[UIColor colorWithRed:0.05 green:0.47 blue:0.34 alpha:1.0]];
                    ss.doneButton.hidden = NO;
                    ss.retryButton.hidden = YES;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [ss finish];
                    });
                } else if (err) {
                    [ss failWithMessage:[NSString stringWithFormat:@"打印失败：%@", err.localizedDescription ?: @"未知错误"]];
                } else {
                    [ss setStatus:@"已取消打印。想再打一次，点下面的「重新打印」。" color:[UIColor colorWithRed:0.32 green:0.37 blue:0.48 alpha:0.95]];
                    ss.retryButton.hidden = NO;
                    ss.doneButton.hidden = NO;
                }
            });
        }];
        if (!ok) {
            self.presenting = NO;
            [self.spinner stopAnimating];
            [self failWithMessage:@"系统打印面板没弹出来，请点「重新打印」再试。"];
            return;
        }
        // 超时兜底：只有面板真的没弹出来（delegate 没回调 didPresent）才算失败。
        // 注意 completionHandler 是在打印结束/取消、面板收起时才回调，不是面板弹出时回调；
        // 用户慢慢选打印机超过 4 秒是常态，不能当成「没弹出来」。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LocalPrintViewController *ss = ws;
            if (!ss || gen != ss.presentGeneration) return;
            if (ss.panelDidPresent) return;
            if (!ss.presenting) return;
            ss.presenting = NO;
            [ss.spinner stopAnimating];
            [ss failWithMessage:@"打印面板没弹出来，请点「重新打印」再试，或改用分享列表里的「远程打印」。"];
        });
    } @catch (NSException *e) {
        self.presenting = NO;
        [self.spinner stopAnimating];
        [self failWithMessage:[NSString stringWithFormat:@"系统打印面板没弹出来：%@", e.reason ?: e.name ?: @"未知原因"]];
    }
}

#pragma mark - UIPrintInteractionControllerDelegate

- (void)printInteractionControllerDidPresentPrinterOptions:(UIPrintInteractionController *)printInteractionController {
    self.panelDidPresent = YES;
}

#pragma mark - 小工具 / 按钮

- (BOOL)sizeExceedsLocalPrintLimit:(unsigned long long)bytes {
    return bytes > (50ull * 1024ull * 1024ull);
}

- (NSString *)localPrintTooBigMessage {
    return @"这个文件太大了（超过 50MB），本地打印容易闪退。请改用分享列表里的「远程打印」。";
}

- (void)setStatus:(NSString *)text color:(UIColor *)color {
    self.statusLabel.text = text ?: @"";
    self.statusLabel.textColor = color ?: [UIColor colorWithRed:0.32 green:0.37 blue:0.48 alpha:0.95];
}

- (void)failWithMessage:(NSString *)msg {
    [self.spinner stopAnimating];
    [self setStatus:msg color:[UIColor systemRedColor]];
    self.retryButton.hidden = (self.fileData.length == 0);
    self.doneButton.hidden = NO;
}

- (void)onRetry {
    [self presentPrintPanel];
}

- (void)onCancel { [self finish]; }
- (void)onDone { [self finish]; }

- (void)finish {
    if (self.finished) return;
    self.finished = YES;
    [self.extensionContext completeRequestReturningItems:@[] completionHandler:nil];
}

@end