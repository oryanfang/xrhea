// 低电量模式（「设置 › xrhea › 低电量模式」）：自动开关系统的低电量模式，并把「保持高刷新率」的开关传给 backboardd（Backboard/Tweak.x）。
//   lpmBelowOn + lpmBelow（滑块 0～100%，推荐 20）：没接电源、电量掉到这个数时开一次（这次放电期间只开一次，用户手动关掉就不再开）
//   lpmOffOn + lpmOffAt（滑块 0～100%，推荐 80）：接着电源充到这个数时关（不管是谁开的）。lpmCharging 开着时不起作用：充电过程中一直保持开
//   lpmLocked：锁屏时开，解锁时关——只关自己开的那次；锁屏期间电量掉到 lpmBelow 以下的，解锁后保持开着
//     「锁屏」= lockstate 锁着，且锁上以后背光离开过亮屏（熄屏或全天候显示）。
//     在主屏幕上拉下通知中心时 lockstate 也会变成锁着，但屏幕一直亮，不算，否则拉一下通知中心就会开低电量模式
//   lpmCharging：插上电源时开，拔线时关——只关自己开的（用户在插电前手动开着的不动；lpmBelow、锁屏开的由它接管，拔线时一起关）
//     系统（powerd）充到 80% 会自动关一次低电量模式，关的时候发 com.apple.system.lowpowermode.auto_disabled，用户手动关不发：
//     收到它就开回来，用户关的不动。在 80% 以上开的，powerd 不会再关，所以只会开回来一次
//   什么时候开、什么时候关的判断都在 Shared/XRHLowPowerRules.m（tests/ 里有单元测试），这里只读状态、执行动作
// 开关低电量模式：iOS 17 用 _CDBatterySaver（CoreDuet），没有就试 _PMLowPowerMode（LowPowerMode.framework）
#import "XRHCommon.h"
#import "XRHLowPowerRules.h"
#import <notify.h>
#import <dlfcn.h>

static XRHLPMState gLPM;   // 现在的低电量模式是谁开的、上次的电源状态等
static int gLockToken = -1;
static BOOL gDarkSinceLock;  // 这次锁上以后，背光离开过亮屏（熄屏 / 全天候显示）

// 「是我们开的」要存到文件里：只放内存的话，锁屏时开了低电量、接着 SpringBoard 注销或手机重启，
// 新进程不知道是自己开的，解锁时就不敢关，低电量模式会一直开着
static void XRHSaveLPMOwner(void) {
    static int saved = -1;
    if ((int)gLPM.owner == saved) return;
    saved = gLPM.owner;
    [@{@"lock": @(saved == XRHLPMOwnerLock), @"charge": @(saved == XRHLPMOwnerCharge), @"low": @(saved == XRHLPMOwnerLow)}
        writeToFile:XRH_LPM_OWNER_FILE atomically:YES];
}

static XRHLPMOwner XRHSavedLPMOwner(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:XRH_LPM_OWNER_FILE];
    if ([d[@"charge"] boolValue]) return XRHLPMOwnerCharge;
    if ([d[@"lock"] boolValue]) return XRHLPMOwnerLock;
    return [d[@"low"] boolValue] ? XRHLPMOwnerLow : XRHLPMOwnerNone;
}

static NSString *XRHLPMOwnerName(XRHLPMOwner owner) {
    switch (owner) {
        case XRHLPMOwnerLock: return @"锁屏";
        case XRHLPMOwnerCharge: return @"插电";
        case XRHLPMOwnerLow: return @"电量低";
        case XRHLPMOwnerNone: break;
    }
    return @"无";
}

static BOOL XRHLPMOn(void) {
    return NSProcessInfo.processInfo.lowPowerModeEnabled;
}

static BOOL XRHSetLPM(BOOL on, NSString *why) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/CoreDuet.framework/CoreDuet", RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/LowPowerMode.framework/LowPowerMode", RTLD_LAZY);
    });
    BOOL ok = NO;
    if (XRHClassResponds("_CDBatterySaver", @[@"batterySaver"])) {
        id saver = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("_CDBatterySaver"), NSSelectorFromString(@"batterySaver"));
        SEL set = NSSelectorFromString(@"setPowerMode:error:");
        if ([saver respondsToSelector:set]) {
            NSError *err = nil;
            ok = ((BOOL (*)(id, SEL, long, NSError **))objc_msgSend)(saver, set, on ? 1 : 0, &err);
        }
    } else if (XRHClassResponds("_PMLowPowerMode", @[@"sharedInstance"])) {
        id pm = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("_PMLowPowerMode"), NSSelectorFromString(@"sharedInstance"));
        SEL set = NSSelectorFromString(@"setPowerMode:fromSource:");
        if ([pm respondsToSelector:set]) {
            ((void (*)(id, SEL, long, id))objc_msgSend)(pm, set, on ? 1 : 0, @"xrhea");
            ok = YES;
        }
    }
    XRHDebugLog(@"[LowPower] 低电量模式 → %d（%@）ok=%d", on, why, ok);
    XRHEvent("sb", @"低电量模式 → %@（%@）ok=%d", on ? @"开" : @"关", why, ok);
    return ok;
}

static BOOL XRHLocked(void) {
    if (gLockToken < 0) return NO;
    uint64_t state = 0;
    notify_get_state(gLockToken, &state);
    return state != 0;
}

// 背光现在是不是亮屏（SBBacklightController：1 亮 / 3 全天候显示 / 4 熄）；读不到就看 Darwin 熄屏通知
static BOOL XRHScreenDark(void) {
    Class bl = objc_getClass("SBBacklightController");
    if (XRHClassResponds("SBBacklightController", @[@"backlightState"]) && [bl respondsToSelector:@selector(sharedInstance)]) {
        id c = ((id (*)(id, SEL))objc_msgSend)(bl, @selector(sharedInstance));
        if (c) return ((long (*)(id, SEL))objc_msgSend)(c, NSSelectorFromString(@"backlightState")) != 1;
    }
    static int token = -1;
    if (token < 0) notify_register_check("com.apple.springboard.hasBlankedScreen", &token);
    uint64_t state = 0;
    if (token >= 0) notify_get_state(token, &state);
    return state != 0;
}

// 真的锁屏了：锁着，而且锁上以后熄过屏（只拉下通知中心不算）
static BOOL XRHReallyLocked(void) {
    if (XRHLocked() && XRHScreenDark()) gDarkSinceLock = YES;
    return XRHLocked() && gDarkSinceLock;
}

// 开关关着时返回 0；数值是滑块存的（默认 = 推荐值）
static int XRHLPMBelow(void) { return XRHOn(@"lpmBelowOn") ? (int)lround(XRHDouble(@"lpmBelow", 20, 0, 100)) : 0; }
static int XRHLPMOffAt(void) { return XRHOn(@"lpmOffOn") ? (int)lround(XRHDouble(@"lpmOffAt", 80, 0, 100)) : -1; }   // 关着是 −1（0% = 一插电就关）

static XRHLPMConfig XRHLPMCurrentConfig(void) {
    return (XRHLPMConfig){.charging = XRHOn(@"lpmCharging"), .locked = XRHOn(@"lpmLocked"), .below = XRHLPMBelow(), .offAt = XRHLPMOffAt()};
}

static XRHLPMInput XRHLPMCurrentInput(void) {
    return (XRHLPMInput){
        .now = NSProcessInfo.processInfo.systemUptime, .level = XRBatteryLevel(), .connected = XRBatteryExternalConnected(),
        .locked = XRHLocked(), .reallyLocked = XRHReallyLocked(), .lpmOn = XRHLPMOn(),
    };
}

// 执行规则返回的动作，存归属；before 是处理这个事件之前的归属
static void XRHLPMFinish(XRHLPMAction action, const XRHLPMConfig *c, const XRHLPMInput *in, XRHLPMOwner before) {
    NSString *why = nil;
    switch (action) {
        case XRHLPMDoNothing: break;
        case XRHLPMOnPlug: why = @"插上电源"; break;
        case XRHLPMOnLow: why = [NSString stringWithFormat:@"电量 %.0f%% ≤ %d%%", in->level, c->below]; break;
        case XRHLPMOnLock: why = @"锁屏"; break;
        case XRHLPMOnSystemOff: why = [NSString stringWithFormat:@"充到 %.0f%% 被系统自动关了，开回来", in->level]; break;
        case XRHLPMOffUnplug: why = @"拔线"; break;
        case XRHLPMOffLevel: why = [NSString stringWithFormat:@"充到 %.0f%% ≥ %d%%", in->level, c->offAt]; break;
        case XRHLPMOffUnlock: why = @"解锁"; break;
    }
    if (why) {
        BOOL on = XRHLPMActionIsOn(action);
        if (!XRHSetLPM(on, why) && on) XRHLPMRulesOnFailed(&gLPM);
    } else if (gLPM.owner != before) {
        // 不是我们动的手，归属却变了：被用户或系统关掉，或者换了规则接管
        if (gLPM.owner == XRHLPMOwnerNone) XRHEvent("sb", @"低电量模式被用户或系统关掉（原来归：%@）", XRHLPMOwnerName(before));
        else XRHEvent("sb", @"低电量模式改归：%@ → %@", XRHLPMOwnerName(before), XRHLPMOwnerName(gLPM.owner));
    }
    XRHSaveLPMOwner();
}

// 电量、电源变了
static void XRHLowPowerTick(void) {
    if (![XRHPrefs shared].enabled) return;
    XRHLPMConfig c = XRHLPMCurrentConfig();
    XRHLPMInput in = XRHLPMCurrentInput();
    if (isnan(in.level)) return;
    XRHLPMOwner before = gLPM.owner;
    XRHLPMFinish(XRHLPMRulesTick(&gLPM, &c, &in), &c, &in, before);
}

static void XRHLockChanged(void) {
    if (!XRHLocked()) gDarkSinceLock = NO;
    if (![XRHPrefs shared].enabled) return;
    XRHLPMConfig c = XRHLPMCurrentConfig();
    XRHLPMInput in = XRHLPMCurrentInput();
    XRHLPMOwner before = gLPM.owner;
    XRHLPMFinish(XRHLPMRulesLockChanged(&gLPM, &c, &in), &c, &in, before);
}

// 低电量模式被开关了（不管是谁）
static void XRHLPMModeChanged(void) {
    if (![XRHPrefs shared].enabled) return;
    XRHLPMConfig c = XRHLPMCurrentConfig();
    XRHLPMInput in = XRHLPMCurrentInput();
    XRHLPMOwner before = gLPM.owner;
    XRHLPMRulesModeChanged(&gLPM, &in);
    XRHLPMFinish(XRHLPMDoNothing, &c, &in, before);
}

// powerd 充到 80% 自动关掉了低电量模式
static void XRHLPMSystemOff(void) {
    XRHEvent("sb", @"系统自动关了低电量模式 电量 %.0f%%", XRBatteryLevel());
    if (![XRHPrefs shared].enabled) return;
    XRHLPMConfig c = XRHLPMCurrentConfig();
    XRHLPMInput in = XRHLPMCurrentInput();
    XRHLPMOwner before = gLPM.owner;
    XRHLPMFinish(XRHLPMRulesSystemOff(&gLPM, &c, &in), &c, &in, before);
}

// Tweak.x 的背光 hook 转过来：锁着时第一次熄屏 / 进全天候显示，才算真的锁屏
void XRHLowPowerBacklightChanged(long state) {
    if (state == 1 || !XRHLocked() || gDarkSinceLock) return;
    gDarkSinceLock = YES;
    XRHLockChanged();
}

// 保持高刷新率（低电量模式下）：backboardd 读不到偏好，用 Darwin 通知的状态值传过去（1 = 开），见 Backboard/Tweak.x
void XRHSyncHighRefresh(void) {
    static int token = -1;
    if (token < 0 && notify_register_check("com.xyrith.xrhea/keep-high-refresh", &token) != NOTIFY_STATUS_OK) return;
    uint64_t v = [XRHPrefs shared].enabled && XRHOn(@"lpmKeepHighRefresh") ? 1 : 0;
    uint64_t old = 0;
    notify_get_state(token, &old);
    if (old == v) return;
    notify_set_state(token, v);
    notify_post("com.xyrith.xrhea/keep-high-refresh");
    XRHDebugLog(@"[LowPower] 保持高刷新率 → %llu", v);
    XRHEvent("sb", @"保持高刷新率 → %llu（通知 backboardd）", v);
}

void XRHInitLowPower(void) {
    XRHAddRefresher(@[@"lpmKeepHighRefresh"], ^{ XRHSyncHighRefresh(); });
    int token;
    notify_register_dispatch("com.apple.system.powersources.percent", &token, dispatch_get_main_queue(), ^(int t) { XRHLowPowerTick(); });
    notify_register_dispatch("com.apple.system.powersources.source", &token, dispatch_get_main_queue(), ^(int t) { XRHLowPowerTick(); });
    notify_register_dispatch("com.apple.springboard.lockstate", &gLockToken, dispatch_get_main_queue(), ^(int t) { XRHLockChanged(); });
    notify_register_dispatch("com.apple.system.lowpowermode.auto_disabled", &token, dispatch_get_main_queue(), ^(int t) { XRHLPMSystemOff(); });
    [NSNotificationCenter.defaultCenter addObserverForName:NSProcessInfoPowerStateDidChangeNotification object:nil queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) { XRHLPMModeChanged(); }];
#if XRH_DEBUG
    // 调试：com.xyrith.xrhea/test-lpm 切换一次低电量模式，确认开关接口能用
    notify_register_dispatch("com.xyrith.xrhea/test-lpm", &token, dispatch_get_main_queue(), ^(int t) {
        XRHDebugLog(@"[LowPower] test-lpm CD=%d PM=%d now=%d", objc_getClass("_CDBatterySaver") != nil, objc_getClass("_PMLowPowerMode") != nil, XRHLPMOn());
        XRHSetLPM(!XRHLPMOn(), @"测试");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ XRHDebugLog(@"[LowPower] test-lpm 之后 now=%d", XRHLPMOn()); });
    });
#endif
    // 接回注销 / 重启前的归属；低电量模式已经被关掉（用户或系统）就作废
    XRHLPMInput in = XRHLPMCurrentInput();
    XRHLPMRulesInit(&gLPM, &in, [XRHPrefs shared].enabled ? XRHSavedLPMOwner() : XRHLPMOwnerNone);
    if (gLPM.owner != XRHLPMOwnerNone) XRHEvent("sb", @"低电量模式是注销前我们开的（%@），接着管", XRHLPMOwnerName(gLPM.owner));
    XRHLowPowerTick();
    if (gLPM.owner == XRHLPMOwnerLock && !XRHLocked()) XRHLockChanged();   // 注销期间已经解锁了：按解锁处理
    XRHSaveLPMOwner();
}
