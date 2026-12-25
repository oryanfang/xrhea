// 低电量模式的自动开关规则：只有判断，不碰系统接口，Mac 上可以直接测（sh tests/run.sh）。
// Tweak/LowPower.m 负责读状态、把事件送进来、执行返回的动作。
#pragma once
#include <stdbool.h>

// 现在的低电量模式算谁开的。只关自己开的，所以每次开都要记清楚
typedef enum {
    XRHLPMOwnerNone = 0,   // 没开，或者是用户 / 系统开的
    XRHLPMOwnerLock,       // 锁屏时开的：解锁时关
    XRHLPMOwnerCharge,     // 充电时开的：拔线时关
    XRHLPMOwnerLow,        // 电量低开的：拔线、解锁都不关，但插上电源后交给「充电时开启」
} XRHLPMOwner;

typedef enum {
    XRHLPMDoNothing = 0,
    XRHLPMOnPlug,          // 开：插上电源
    XRHLPMOnLow,           // 开：电量低
    XRHLPMOnLock,          // 开：锁屏
    XRHLPMOnSystemOff,     // 开：充电中被系统自动关掉，再开回来
    XRHLPMOffUnplug,       // 关：拔线
    XRHLPMOffLevel,        // 关：充到设定电量
    XRHLPMOffUnlock,       // 关：解锁
} XRHLPMAction;

typedef struct {
    bool charging;         // 充电时开启
    bool locked;           // 锁屏时开启
    int below;             // 低电量时开启的电量，0 = 关着
    int offAt;             // 充电后关闭的电量，-1 = 关着（0 = 一插电就关）
} XRHLPMConfig;

typedef struct {
    double now;            // 单调时间，秒
    double level;          // 电量 %
    bool connected;        // 接着电源
    bool locked;           // lockstate 锁着
    bool reallyLocked;     // 锁着，而且锁上以后熄过屏
    bool lpmOn;            // 系统报告的低电量模式状态
} XRHLPMInput;

typedef struct {
    XRHLPMOwner owner;
    XRHLPMOwner lost;      // 被外面（用户或系统）关掉之前是谁的
    double lostAt;
    bool connected;        // 上次看到的电源状态
    bool lowFired;         // 这次放电期间「低电量时开启」已经触发过
    bool commanded;        // 我们最近一次设成了什么
    double commandedAt;
} XRHLPMState;

// 启动时调一次：owner 是注销前存下来的归属
void XRHLPMRulesInit(XRHLPMState *s, const XRHLPMInput *in, XRHLPMOwner savedOwner);

// 下面每个事件最多返回一个动作；返回时 s 已经按动作成功更新，开失败时调 XRHLPMRulesOnFailed
XRHLPMAction XRHLPMRulesTick(XRHLPMState *s, const XRHLPMConfig *c, const XRHLPMInput *in);         // 电量、电源变了
XRHLPMAction XRHLPMRulesLockChanged(XRHLPMState *s, const XRHLPMConfig *c, const XRHLPMInput *in);  // 锁屏 / 解锁
XRHLPMAction XRHLPMRulesSystemOff(XRHLPMState *s, const XRHLPMConfig *c, const XRHLPMInput *in);    // 系统充到 80% 自动关了
void XRHLPMRulesModeChanged(XRHLPMState *s, const XRHLPMInput *in);                                 // 低电量模式被开关了（不管是谁）
void XRHLPMRulesOnFailed(XRHLPMState *s);

static inline bool XRHLPMActionIsOn(XRHLPMAction a) { return a >= XRHLPMOnPlug && a <= XRHLPMOnSystemOff; }
