#import "LastScreenPrefsController.h"
#import <UIKit/UIKit.h>

@implementation LastScreenPrefsController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

#pragma mark - 打开面板 / 清空

/// 让 SpringBoard 侧弹出「回到刚才」面板（action 必须带冒号）
- (void)openPanel:(PSSpecifier *)specifier {
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.jiboteng.lastscreen/openPanel"),
        NULL, NULL, true);
}

- (void)clearAll:(PSSpecifier *)specifier {
    NSString *directory = @"/var/mobile/Library/LastScreen";
    NSFileManager *manager = [NSFileManager defaultManager];
    for (NSString *file in [manager contentsOfDirectoryAtPath:directory
                                                        error:nil]) {
        if ([file isEqualToString:@"button.plist"]) continue;
        [manager removeItemAtPath:[directory stringByAppendingPathComponent:file]
                            error:nil];
    }
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"已清空"
                                            message:@"所有 App 的上次画面记录都删掉了。"
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 赞助 / QQ 群 / 作者源

/// 弹出赞助面板：半透明蒙层 + 圆角卡片 + 收款码
- (void)showSponsor:(PSSpecifier *)specifier {
    UIViewController *vc = [[UIViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];

    UIControl *backdrop = [[UIControl alloc] initWithFrame:vc.view.bounds];
    backdrop.backgroundColor = [UIColor clearColor];
    [backdrop addTarget:self action:@selector(closeSponsorPanel)
       forControlEvents:UIControlEventTouchUpInside];
    [vc.view addSubview:backdrop];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor secondarySystemBackgroundColor];
    card.layer.cornerRadius = 16.0;
    card.layer.masksToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [vc.view addSubview:card];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"赞助一下（喝杯饮料）";
    title.font = [UIFont boldSystemFontOfSize:17];
    title.textAlignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:title];

    UIImage *qrImage = [UIImage imageNamed:@"SponsorQR.png"
                                  inBundle:[NSBundle bundleForClass:[self class]]
             compatibleWithTraitCollection:nil];
    UIImageView *qr = [[UIImageView alloc] initWithImage:qrImage];
    qr.contentMode = UIViewContentModeScaleAspectFit;
    qr.layer.cornerRadius = 8.0;
    qr.layer.masksToBounds = YES;
    qr.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:qr];

    UILabel *hint = [[UILabel alloc] init];
    hint.text = qrImage ? @"微信扫一扫上面的二维码即可赞助，也可以截图后从相册选图付款"
                        : @"收款码图片缺失，请重新安装插件后再试";
    hint.font = [UIFont systemFontOfSize:13];
    hint.textColor = [UIColor secondaryLabelColor];
    hint.textAlignment = NSTextAlignmentCenter;
    hint.numberOfLines = 0;
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:hint];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:15];
    [close addTarget:self action:@selector(closeSponsorPanel)
    forControlEvents:UIControlEventTouchUpInside];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:close];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:vc.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:vc.view.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:300.0],

        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:16.0],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],

        [qr.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12.0],
        [qr.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [qr.widthAnchor constraintEqualToConstant:200.0],
        [qr.heightAnchor constraintEqualToConstant:272.0],

        [hint.topAnchor constraintEqualToAnchor:qr.bottomAnchor constant:10.0],
        [hint.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20.0],
        [hint.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20.0],

        [close.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:6.0],
        [close.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [close.heightAnchor constraintEqualToConstant:40.0],
        [close.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10.0],
    ]];

    [self presentViewController:vc animated:YES completion:nil];
}

- (void)closeSponsorPanel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

/// 添加作者源：优先 Sileo，其次 Zebra，最后退回网页
- (void)openRepo:(PSSpecifier *)specifier {
    NSString *repo = @"https://xiaohuoche1.github.io/jibo-repo/";
    NSArray<NSString *> *candidates = @[
        [NSString stringWithFormat:@"sileo://source/%@", repo],
        [NSString stringWithFormat:@"zbra://sources/add/%@", repo],
        repo
    ];
    [self ls_openURLList:candidates index:0];
}

/// 依次尝试候选 URL，前一个打不开就试下一个
- (void)ls_openURLList:(NSArray<NSString *> *)urls index:(NSUInteger)index {
    if (index >= urls.count) return;
    NSURL *url = [NSURL URLWithString:urls[index]];
    if (!url) {
        [self ls_openURLList:urls index:index + 1];
        return;
    }
    [[UIApplication sharedApplication] openURL:url
                                       options:@{}
                             completionHandler:^(BOOL ok) {
        if (!ok) [self ls_openURLList:urls index:index + 1];
    }];
}

/// 加入 QQ 群：优先群名片深链，失败退回网页
- (void)joinQQGroup:(PSSpecifier *)specifier {
    NSURL *qq = [NSURL URLWithString:@"mqqapi://card/show_pslcard?src_type=internal"
                                     @"&version=1&uin=934601686&card_type=group&source=qrcode"];
    if (!qq) return;
    [[UIApplication sharedApplication] openURL:qq
                                       options:@{}
                             completionHandler:^(BOOL ok) {
        if (ok) return;
        NSURL *web = [NSURL URLWithString:@"https://qun.qq.com/"];
        if (web) {
            [[UIApplication sharedApplication] openURL:web
                                               options:@{}
                                     completionHandler:nil];
        }
    }];
}


@end

@interface LastScreenPrefsController (Excluded)
- (void)editExcluded:(PSSpecifier *)specifier;
@end
#pragma mark - 选择不记录的 App

static NSString *LSCurrentExcludedText(void) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(
        CFSTR("excludedBundleIDs"), CFSTR("com.jiboteng.lastscreen"));
    NSString *text = nil;
    if (value && CFGetTypeID(value) == CFStringGetTypeID()) {
        text = [(__bridge NSString *)value copy];
    }
    if (value) CFRelease(value);
    if (![text length]) {
        text = @"com.alipay.iphoneclient,com.unionpay.chsp,"
                "com.agilebits.onepassword-ios,com.8bit.bitwarden,"
                "com.google.Authenticator,com.microsoft.Authenticator,"
                "com.apple.Passbook,com.apple.Preferences,com.apple.camera,"
                "com.apple.springboard";
    }
    return text;
}

static NSMutableSet *LSCurrentExcludedSet(void) {
    NSMutableSet *set = [NSMutableSet set];
    NSCharacterSet *separators =
        [NSCharacterSet characterSetWithCharactersInString:@",; \n\r\t"];
    for (NSString *part in [LSCurrentExcludedText()
             componentsSeparatedByCharactersInSet:separators]) {
        if ([part length]) [set addObject:part];
    }
    return set;
}

static void LSSaveExcludedSet(NSSet *set) {
    NSArray *sorted = [[set allObjects]
        sortedArrayUsingSelector:@selector(compare:)];
    NSString *text = [sorted componentsJoinedByString:@","];
    CFPreferencesSetAppValue(CFSTR("excludedBundleIDs"),
                             (__bridge CFStringRef)text,
                             CFSTR("com.jiboteng.lastscreen"));
    CFPreferencesAppSynchronize(CFSTR("com.jiboteng.lastscreen"));
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.jiboteng.lastscreen/preferences.changed"),
        NULL, NULL, true);
}

@interface LSExcludedPickerController : UITableViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *apps;
@property (nonatomic, strong) NSMutableSet<NSString *> *excluded;
@end

@implementation LSExcludedPickerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"不记录的 App";
    self.tableView.rowHeight = 52.0;
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"取消"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(ls_cancel)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"保存"
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(ls_save)];
}

- (void)ls_cancel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)ls_save {
    LSSaveExcludedSet(self.excluded);
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.apps.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"LSAppCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:identifier];
    }
    NSDictionary *app = self.apps[(NSUInteger)indexPath.row];
    cell.textLabel.text = app[@"name"];
    cell.detailTextLabel.text = app[@"id"];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:11];
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = [self.excluded containsObject:app[@"id"]]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.tintColor = [UIColor systemGreenColor];
    return cell;
}

- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *app = self.apps[(NSUInteger)indexPath.row];
    NSString *bundleID = app[@"id"];
    if ([self.excluded containsObject:bundleID]) {
        [self.excluded removeObject:bundleID];
    } else {
        [self.excluded addObject:bundleID];
    }
    [tableView reloadRowsAtIndexPaths:@[indexPath]
                     withRowAnimation:UITableViewRowAnimationNone];
}

@end

@implementation LastScreenPrefsController (Excluded)

- (void)editExcluded:(PSSpecifier *)specifier {
    NSMutableArray *list = [NSMutableArray array];
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (workspaceClass) {
        SEL defaultSel = NSSelectorFromString(@"defaultWorkspace");
        id workspace = [workspaceClass respondsToSelector:defaultSel]
            ? ((id (*)(id, SEL))[workspaceClass methodForSelector:defaultSel])(
                  workspaceClass, defaultSel)
            : nil;
        SEL allSel = NSSelectorFromString(@"allInstalledApplications");
        NSArray *apps = nil;
        if (workspace && [workspace respondsToSelector:allSel]) {
            apps = ((id (*)(id, SEL))[workspace methodForSelector:allSel])(
                workspace, allSel);
        }
        for (id proxy in apps) {
            NSString *bundleID = nil;
            NSString *name = nil;
            @try {
                bundleID = [proxy valueForKey:@"bundleIdentifier"];
                name = [proxy valueForKey:@"localizedName"];
            } @catch (__unused NSException *exception) {
                continue;
            }
            if (![bundleID isKindOfClass:[NSString class]] || ![bundleID length]) {
                continue;
            }
            if ([[bundleID lowercaseString] hasPrefix:@"com.apple."] &&
                ![bundleID isEqualToString:@"com.apple.Preferences"] &&
                ![bundleID isEqualToString:@"com.apple.camera"] &&
                ![bundleID isEqualToString:@"com.apple.Passbook"] &&
                ![bundleID isEqualToString:@"com.apple.springboard"]) {
                continue;
            }
            if (![name isKindOfClass:[NSString class]] || ![name length]) {
                name = bundleID;
            }
            [list addObject:@{ @"id": bundleID, @"name": name }];
        }
    }

    if (!list.count) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"读取应用列表失败"
                             message:@"请手动填写 Bundle ID，多个用逗号分隔。"
                      preferredStyle:UIAlertControllerStyleAlert];
        NSString *current = LSCurrentExcludedText();
        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.text = current;
            field.placeholder = @"com.example.app,com.example.two";
        }];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"保存"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            NSString *text = alert.textFields.firstObject.text ?: @"";
            NSMutableSet *set = [NSMutableSet set];
            NSCharacterSet *separators =
                [NSCharacterSet characterSetWithCharactersInString:@",; \n\r\t"];
            for (NSString *part in [text componentsSeparatedByCharactersInSet:separators]) {
                if ([part length]) [set addObject:part];
            }
            LSSaveExcludedSet(set);
            [self reloadSpecifiers];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];

    LSExcludedPickerController *picker =
        [[LSExcludedPickerController alloc] initWithStyle:UITableViewStylePlain];
    picker.apps = list;
    picker.excluded = LSCurrentExcludedSet();
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:picker];
    [self presentViewController:nav animated:YES completion:nil];
}

@end
