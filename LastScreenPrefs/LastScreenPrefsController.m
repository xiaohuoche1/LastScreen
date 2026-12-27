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
        CFSTR("com.zhangyu.lastscreen/openPanel"),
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
