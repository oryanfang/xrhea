#include "XRHLowPowerRules.h"

// 刚设完时系统报告的状态会晚一点才变，这段时间按我们设的算；
// 否则快速插拔时会把「刚开还没生效」当成被用户关了，或者把「刚关还没生效」当成本来就开着
#define XRH_LPM_SETTLE 2.0
// 「被关掉」和「系统自动关」的通知前后脚到，隔得更久的就不是同一次
#define XRH_LPM_LOST_WINDOW 10.0

static bool XRHLPMIsOn(const XRHLPMState *s, const XRHLPMInput *in) {
    double since = in->now - s->commandedAt;
    if (since >= 0 && since < XRH_LPM_SETTLE) return s->commanded;
    return in->lpmOn;
}

static XRHLPMAction XRHLPMTurnOn(XRHLPMState *s, const XRHLPMInput *in, XRHLPMOwner owner, XRHLPMAction action) {
    s->owner = owner;
    s->lost = XRHLPMOwnerNone;
    s->commanded = true;
    s->commandedAt = in->now;
    return action;
}

static XRHLPMAction XRHLPMTurnOff(XRHLPMState *s, const XRHLPMInput *in, XRHLPMAction action) {
    s->owner = XRHLPMOwnerNone;
    s->lost = XRHLPMOwnerNone;
    s->commanded = false;
    s->commandedAt = in->now;
    return action;
}

// 我们开的被外面关掉了：归属作废，之后用户自己再开的就不会被拔线、解锁误关
static bool XRHLPMSync(XRHLPMState *s, const XRHLPMInput *in) {
    bool on = XRHLPMIsOn(s, in);
    if (!on && s->owner != XRHLPMOwnerNone) {
        s->lost = s->owner;
        s->lostAt = in->now;
        s->owner = XRHLPMOwnerNone;
    }
    return on;
}

void XRHLPMRulesInit(XRHLPMState *s, const XRHLPMInput *in, XRHLPMOwner savedOwner) {
    *s = (XRHLPMState){0};
    s->commandedAt = -1000;
    s->lostAt = -1000;
    s->connected = in->connected;   // 注销时本来就插着线：不算新插上
    if (!in->lpmOn) return;         // 注销期间已经被关掉：归属作废
    s->owner = savedOwner;
    if (savedOwner == XRHLPMOwnerCharge) s->connected = true;   // 注销期间拔了线：下一次 Tick 按拔线处理
}

XRHLPMAction XRHLPMRulesTick(XRHLPMState *s, const XRHLPMConfig *c, const XRHLPMInput *in) {
    bool on = XRHLPMSync(s, in);
    bool plugged = in->connected && !s->connected, unplugged = !in->connected && s->connected;
    s->connected = in->connected;
    bool low = c->below > 0 && in->level <= c->below;

    if (plugged && c->charging) {
        if (!on) return XRHLPMTurnOn(s, in, XRHLPMOwnerCharge, XRHLPMOnPlug);
        if (s->owner == XRHLPMOwnerLock) s->owner = XRHLPMOwnerCharge;   // 不接管的话，插着电一解锁就被关
    }
    // 电量低开的也要接管：否则充一会儿、没到系统自动关的电量就拔线时，没有任何规则会关它
    if (in->connected && c->charging && s->owner == XRHLPMOwnerLow) s->owner = XRHLPMOwnerCharge;

    if (unplugged && s->owner == XRHLPMOwnerCharge) {
        if (low) s->owner = XRHLPMOwnerLow;   // 拔线时电量还低：留着，下次插电再接管
        else if (c->locked && in->reallyLocked) s->owner = XRHLPMOwnerLock;   // 锁着屏：解锁时再关
        else return XRHLPMTurnOff(s, in, XRHLPMOffUnplug);
    }

    if (in->connected || !low) s->lowFired = false;
    else if (!s->lowFired) {
        s->lowFired = true;
        if (!on) return XRHLPMTurnOn(s, in, XRHLPMOwnerLow, XRHLPMOnLow);
        if (s->owner == XRHLPMOwnerLock) s->owner = XRHLPMOwnerLow;   // 现在是因为电量低开着，解锁时别关
    }

    // 「充电时开启」优先：开着它时整个充电过程都保持低电量模式，不按电量关。
    // 锁屏开的那次，锁着时不因为充电去关（解锁时会关）
    if (c->offAt >= 0 && !c->charging && in->connected && in->level >= c->offAt && on
        && !(s->owner == XRHLPMOwnerLock && in->locked))
        return XRHLPMTurnOff(s, in, XRHLPMOffLevel);
    return XRHLPMDoNothing;
}

XRHLPMAction XRHLPMRulesLockChanged(XRHLPMState *s, const XRHLPMConfig *c, const XRHLPMInput *in) {
    bool on = XRHLPMSync(s, in);
    if (in->locked) {
        if (in->reallyLocked && c->locked && !on) return XRHLPMTurnOn(s, in, XRHLPMOwnerLock, XRHLPMOnLock);
    } else if (s->owner == XRHLPMOwnerLock) {
        return XRHLPMTurnOff(s, in, XRHLPMOffUnlock);
    }
    return XRHLPMDoNothing;
}

XRHLPMAction XRHLPMRulesSystemOff(XRHLPMState *s, const XRHLPMConfig *c, const XRHLPMInput *in) {
    XRHLPMOwner was = s->owner;
    if (was == XRHLPMOwnerNone && in->now - s->lostAt < XRH_LPM_LOST_WINDOW) was = s->lost;
    s->owner = XRHLPMOwnerNone;
    s->lost = XRHLPMOwnerNone;
    // 充电中却归锁屏管，说明充电时开的那次已经被用户手动关过，不再开回来
    if (!in->connected || !c->charging || was == XRHLPMOwnerLock) return XRHLPMDoNothing;
    return XRHLPMTurnOn(s, in, XRHLPMOwnerCharge, XRHLPMOnSystemOff);
}

void XRHLPMRulesModeChanged(XRHLPMState *s, const XRHLPMInput *in) {
    XRHLPMSync(s, in);
}

void XRHLPMRulesOnFailed(XRHLPMState *s) {
    s->owner = XRHLPMOwnerNone;
    s->commandedAt = -1000;
}
