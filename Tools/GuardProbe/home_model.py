"""Offline design check, NOT a PF simulator. No sockets, system calls or real policy data.

Separate physical events from their observation. Explore all interleavings in a
finite abstraction and show a shortest counterexample for each weakened assumption.
"""
from collections import deque
from dataclasses import dataclass, replace


@dataclass(frozen=True)
class State:
    # Actual conditions can change without running any controller code.
    home_link: bool = False
    router_ok: bool = True
    core: bool = False
    dns: bool = True
    controller: bool = True
    # Last published decision. "drain" is closed between road and home.
    gate: str = "closed"
    proof: bool = False
    cached: bool = False  # a home FakeIP and a long-lived socket survive a roam


def steps(s):
    yield "silent roam", replace(s, home_link=not s.home_link)
    yield "router policy/health changes", replace(s, router_ok=not s.router_ok)
    yield "DNS stops/restarts", replace(s, dns=not s.dns)
    if s.gate == "home" and s.home_link and s.router_ok and s.dns and not s.cached:
        yield "cache home answer + open flow", replace(s, cached=True)
    # Termination during drain also needs explicit confirmation of route removal.
    if s.controller and s.gate == "drain" and s.core:
        yield "unload road core", replace(s, core=False)
    if s.core:
        yield "core dies", replace(s, core=False)
    if not s.controller:
        yield "recover closed", replace(s, controller=True, gate="closed", proof=False)
        return
    yield "controller dies", replace(s, controller=False)
    # Any observed change invalidates pending work. A late reply from an old
    # generation cannot set proof. The data path MUST be safe even before this.
    yield "notice change/timeout", replace(s, gate="closed", proof=False)
    if not s.dns:
        return
    if s.gate == "closed":
        if not s.core:
            yield "start road core", replace(s, core=True)
        else:
            yield "verify road", replace(s, gate="road")
    if s.gate == "road" and s.core:
        if s.home_link and s.router_ok and not s.proof:
            yield "verify policy + relay", replace(s, proof=True)
        if s.proof:
            yield "close both paths", replace(s, gate="drain")
    if s.gate == "drain" and s.proof and not s.core and s.home_link and s.router_ok:
        yield "verify removal + recheck relay + publish home", replace(s, gate="home", proof=False)


TARGETS = ("ip", "road-fake", "home-fake", "router-fake")


def send(s, target, fault=None):
    # Abstract outcomes of the proposed data path, separately from the controller.
    if target == "ordinary":
        return "direct"
    if target == "protected-dns":
        if not s.dns:
            return "direct" if fault == "dns-fallback" else "drop"
        return "synthetic-or-empty"
    if target in ("old-flow", "cached-home") and not s.cached:
        return "absent"
    if target == "cached-home":
        target = "home-fake"
    if target == "old-flow":
        # A previous PF permission may outlive both a rule change and the link.
        if fault == "old-pass-state" and not s.home_link:
            return "direct"
        target = "ip"
    if s.gate == "road" and s.core and target in ("ip", "road-fake"):
        return "road-vpn"
    if s.gate == "home" and target in ("ip", "home-fake"):
        if fault == "plain-home" and not s.home_link:
            return "direct"
        if s.home_link and s.router_ok:
            return "router-vpn"
        if fault == "router-fallback" and s.home_link:
            return "direct"
        # Transport may still send encrypted records. No recipient other than
        # the authenticated router can forward the inner flow.
        return "drop"
    # No usable interception / route. The standing physical egress deny is
    # deliberately independent of the last decision and of process liveness.
    blocked = set(TARGETS)
    if fault == "forgotten-pool" and s.gate == "road":
        blocked.remove("home-fake")
    if fault == "late-block" and s.gate == "road" and not s.core:
        blocked.clear()
    return "drop" if target in blocked else "direct"


def explore():
    initial = State()
    traces = {initial: ()}
    queue = deque([initial])
    while queue:
        s = queue.popleft()
        for event, after in steps(s):
            if after not in traces:
                traces[after] = traces[s] + (event,)
                queue.append(after)
    return traces


def counterexample(traces, fault):
    for s, trace in traces.items():
        for target in ("ip", "road-fake", "cached-home", "router-fake", "protected-dns", "old-flow"):
            if send(s, target, fault) == "direct":
                return " -> ".join((*trace, "send " + target))
    return None


def check():
    traces = explore()
    leak = counterexample(traces, None)
    if leak:
        raise AssertionError(leak)
    for s in traces:
        assert send(s, "ordinary") == "direct"
        if s.gate == "home":
            assert not s.core
        if s.gate in ("closed", "drain"):
            assert all(send(s, target) == "drop" for target in TARGETS)
    # A model that just drops everything cannot pass. Exercise a complete trip,
    # including sending before notification and recovering after controller loss.
    s = State(home_link=True)
    for event in ("start road core", "verify road", "verify policy + relay",
                  "close both paths", "unload road core", "verify removal + recheck relay + publish home",
                  "cache home answer + open flow"):
        s = dict(steps(s))[event]
    assert send(s, "ip") == send(s, "home-fake") == "router-vpn"
    assert send(s, "road-fake") == "drop"
    s = dict(steps(s))["controller dies"]
    s = dict(steps(s))["silent roam"]
    assert send(s, "ip") == send(s, "old-flow") == send(s, "home-fake") == "drop"
    for event in ("recover closed", "start road core", "verify road"):
        s = dict(steps(s))[event]
    assert send(s, "ip") == send(s, "road-fake") == "road-vpn"
    assert send(s, "home-fake") == "drop"
    # An observed change cancels pending admission, even after the core is gone.
    for event in ("silent roam", "verify policy + relay", "close both paths",
                  "unload road core", "notice change/timeout"):
        s = dict(steps(s))[event]
    assert not s.proof and s.gate == "closed"
    assert all(next_state.gate != "home" for _, next_state in steps(s))
    for fault in ("plain-home", "old-pass-state", "dns-fallback", "forgotten-pool",
                  "late-block", "router-fallback"):
        trace = counterexample(traces, fault)
        if not trace:
            raise AssertionError("Undetected fault: " + fault)
        print(f"COUNTEREXAMPLE {fault}: {trace}")
    print(f"PASS: {len(traces)} reachable abstract states; conditional on data-path assumptions")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run without -O")
    check()
