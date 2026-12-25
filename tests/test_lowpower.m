// 低电量模式规则的组合测试。用一台假手机模拟系统：
// 电量低于 80% 时开的低电量模式，充到 80% 会被系统关一次；80% 以上开的不会被关（iOS 17.3.1 powerd 的规则）
#include "XRHLowPowerRules.h"
#include <stdio.h>

static XRHLPMState S;
static XRHLPMConfig C;
static XRHLPMInput P;
static bool gArmed;         // 系统会在 80% 自动关
static int gFails, gChecks;
static XRHLPMAction gLast;

#define CHECK(cond) do { gChecks++; if (!(cond)) { gFails++; printf("失败 %s:%d  %s（lpm=%d owner=%d last=%d）\n", __func__, __LINE__, #cond, P.lpmOn, S.owner, gLast); } } while (0)

static void setMode(bool on) { P.lpmOn = on; gArmed = on && P.level < 80; }
static void apply(XRHLPMAction a) { gLast = a; if (a != XRHLPMDoNothing) setMode(XRHLPMActionIsOn(a)); }
static void tick(void) { P.now += 60; apply(XRHLPMRulesTick(&S, &C, &P)); }
static void lockEvent(void) { P.now += 60; apply(XRHLPMRulesLockChanged(&S, &C, &P)); }
static void lock(void) { P.locked = P.reallyLocked = true; lockEvent(); }
static void unlock(void) { P.locked = P.reallyLocked = false; lockEvent(); }
static void user(bool on) { P.now += 60; setMode(on); XRHLPMRulesModeChanged(&S, &P); }
static void plug(void) { P.connected = true; tick(); }
static void unplug(void) { P.connected = false; tick(); }
// modeFirst：系统关掉时，「状态变了」和「自动关」两个通知谁先到
static void levelTo(double level, bool modeFirst) {
    double step = level > P.level ? 1 : -1;
    while (P.level != level) {
        P.level += step;
        if (P.connected && P.level >= 80 && gArmed && P.lpmOn) {
            P.now += 60; setMode(false);
            if (modeFirst) XRHLPMRulesModeChanged(&S, &P);
            apply(XRHLPMRulesSystemOff(&S, &C, &P));
        }
        tick();
    }
}
static void respring(void) { XRHLPMOwner saved = S.owner; P.now += 60; XRHLPMRulesInit(&S, &P, saved); tick(); if (S.owner == XRHLPMOwnerLock && !P.locked) lockEvent(); }
static void start(double level, XRHLPMConfig c) {
    C = c; P = (XRHLPMInput){.now = 5000, .level = level}; gArmed = false; gLast = XRHLPMDoNothing;
    XRHLPMRulesInit(&S, &P, XRHLPMOwnerNone); tick();
}

#define ALL  (XRHLPMConfig){.charging = true, .locked = true, .below = 40, .offAt = 80}
#define ONLY_CHARGING (XRHLPMConfig){.charging = true, .offAt = -1}

static void testChargePast80(void) {
    for (int order = 0; order < 2; order++) {
        start(50, ONLY_CHARGING); plug(); CHECK(P.lpmOn && gLast == XRHLPMOnPlug);
        levelTo(80, order); CHECK(P.lpmOn);
        levelTo(100, order); CHECK(P.lpmOn);
        unplug(); CHECK(!P.lpmOn && gLast == XRHLPMOffUnplug);
        start(50, ALL); plug(); levelTo(100, order); CHECK(P.lpmOn);
        unplug(); CHECK(!P.lpmOn);
    }
}
static void testUserOffStaysOff(void) {
    start(50, ALL); plug(); user(false); CHECK(S.owner == XRHLPMOwnerNone);
    levelTo(100, true); CHECK(!P.lpmOn);
    unplug(); CHECK(!P.lpmOn);
    start(50, ALL); plug(); levelTo(90, true); user(false); levelTo(100, true); CHECK(!P.lpmOn);   // 过了 80% 再手动关
    start(50, ALL); plug(); user(false); lock(); CHECK(P.lpmOn); levelTo(85, true); CHECK(!P.lpmOn);   // 锁屏开的那次被系统关，不升级成充电的
}
static void testUserOwnedKept(void) {
    start(60, ALL); user(true); plug(); levelTo(70, true); unplug(); CHECK(P.lpmOn);   // 插电前手动开的，拔线不动
    start(60, ALL); plug(); user(false); user(true); levelTo(70, true); unplug(); CHECK(P.lpmOn);   // 关掉又自己开的，归用户
    start(60, ALL); user(true); plug(); levelTo(90, true); CHECK(P.lpmOn); unplug(); CHECK(!P.lpmOn);   // 过 80% 开回来的是我们开的，拔线关
}
static void testLowThenUnplugBelow80(void) {   // 真机日志里拔线后一直开着的几次
    start(45, ALL); levelTo(20, true); CHECK(P.lpmOn && S.owner == XRHLPMOwnerLow);
    plug(); levelTo(69, true); unplug(); CHECK(!P.lpmOn);
    start(45, ALL); lock(); levelTo(21, true); CHECK(S.owner == XRHLPMOwnerLow);   // 锁屏期间掉过线
    unlock(); CHECK(P.lpmOn);
    plug(); levelTo(41, true); unplug(); CHECK(!P.lpmOn);
    start(45, ALL); levelTo(20, true); plug(); levelTo(30, true); unplug(); CHECK(P.lpmOn && S.owner == XRHLPMOwnerLow);   // 还低于线：留着
    plug(); levelTo(60, true); unplug(); CHECK(!P.lpmOn);   // 下次插电仍然能接管
    start(45, ALL); C.charging = false; levelTo(20, true); plug(); levelTo(69, true); unplug(); CHECK(P.lpmOn);   // 没开「充电时开启」：不归拔线管
}
static void testLockHandover(void) {
    start(60, ALL); lock(); CHECK(S.owner == XRHLPMOwnerLock); plug(); CHECK(S.owner == XRHLPMOwnerCharge);
    unlock(); CHECK(P.lpmOn); lock(); unplug(); CHECK(P.lpmOn && S.owner == XRHLPMOwnerLock);
    unlock(); CHECK(!P.lpmOn && gLast == XRHLPMOffUnlock);
    start(60, ALL); plug(); lock(); unplug(); levelTo(39, true); unlock(); CHECK(P.lpmOn && S.owner == XRHLPMOwnerLow);   // 交接后又掉过线
    plug(); levelTo(60, true); unplug(); CHECK(!P.lpmOn);
    start(60, ALL); P.locked = true; lockEvent(); CHECK(!P.lpmOn);   // 只拉下通知中心
    plug(); unplug(); CHECK(!P.lpmOn);
}
static void testOffAt(void) {
    start(50, ALL); C.charging = false; user(true); plug(); C.offAt = 60; levelTo(60, true); CHECK(!P.lpmOn && gLast == XRHLPMOffLevel);
    start(70, ALL); C.charging = false; plug(); lock(); C.offAt = 75; levelTo(76, true); CHECK(P.lpmOn); unlock(); CHECK(!P.lpmOn);
    start(50, ALL); C.offAt = 60; plug(); levelTo(70, true); CHECK(P.lpmOn);   // 充电时开启优先
}
static void testRespring(void) {
    start(50, ALL); plug(); respring(); CHECK(S.owner == XRHLPMOwnerCharge); levelTo(90, true); CHECK(P.lpmOn); unplug(); CHECK(!P.lpmOn);
    start(50, ALL); plug(); P.connected = false; respring(); CHECK(!P.lpmOn && gLast == XRHLPMOffUnplug);   // 注销期间拔线
    start(45, ALL); levelTo(30, true); P.connected = true; respring(); CHECK(S.owner == XRHLPMOwnerCharge); levelTo(60, true); unplug(); CHECK(!P.lpmOn);   // 注销期间插线
    start(60, ALL); lock(); P.locked = P.reallyLocked = false; respring(); CHECK(!P.lpmOn);   // 注销期间解锁
    start(60, ALL); plug(); setMode(false); respring(); CHECK(!P.lpmOn && S.owner == XRHLPMOwnerNone);   // 注销期间被关
}
static void testFastReplug(void) {   // 系统报告的状态落后于我们刚设的
    start(60, ALL);
    P.now += 1; P.connected = true; CHECK(XRHLPMRulesTick(&S, &C, &P) == XRHLPMOnPlug);
    P.now += 0.5; XRHLPMRulesModeChanged(&S, &P); CHECK(S.owner == XRHLPMOwnerCharge);   // 还报告关着
    P.now += 0.5; P.connected = false; CHECK(XRHLPMRulesTick(&S, &C, &P) == XRHLPMOffUnplug);
    P.lpmOn = true;   // 迟到的「开」
    P.now += 0.5; P.connected = true; CHECK(XRHLPMRulesTick(&S, &C, &P) == XRHLPMOnPlug);
    P.now += 5; P.connected = false; CHECK(XRHLPMRulesTick(&S, &C, &P) == XRHLPMOffUnplug);
}
static void testOnFailed(void) {
    start(60, ALL); P.now += 60; P.connected = true; CHECK(XRHLPMRulesTick(&S, &C, &P) == XRHLPMOnPlug);
    XRHLPMRulesOnFailed(&S); unplug(); CHECK(gLast == XRHLPMDoNothing);
}

int main(void) {
    testChargePast80(); testUserOffStaysOff(); testUserOwnedKept(); testLowThenUnplugBelow80();
    testLockHandover(); testOffAt(); testRespring(); testFastReplug(); testOnFailed();
    printf("%d 项检查，%d 项失败\n", gChecks, gFails);
    return gFails != 0;
}
