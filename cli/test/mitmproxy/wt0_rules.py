#!/usr/bin/env python3
"""Record iptables commands and decide if a wt0 packet to 8081 is dropped.

NetBird 0.72 inserts an unconditional filter ACCEPT at position 1 after it
sees a filter table. This applies lockdown_wt0_ingress's real command stream,
then those inserts, then the after-up call, and reports the verdict.
"""

import json
import os
import sys

STATE = os.environ.get("WT0_RULES_STATE", "")


def load():
    if not STATE or not os.path.exists(STATE):
        return {"filter": {"INPUT": [], "FORWARD": []}, "mangle": {"PREROUTING": []}}
    with open(STATE) as fh:
        return json.load(fh)


def save(state):
    with open(STATE, "w") as fh:
        json.dump(state, fh)


def parse(argv):
    table = "filter"
    args = list(argv)
    if args and args[0] == "-t":
        table = args[1]
        args = args[2:]
    op = args[0]
    chain = args[1]
    rest = args[2:]
    pos = None
    if op in ("-I", "-D") and rest and rest[0].isdigit():
        pos = int(rest[0])
        rest = rest[1:]
    rule = {"in_iface": None, "ctstate": None, "negate_ctstate": False, "target": None}
    i = 0
    while i < len(rest):
        tok = rest[i]
        if tok == "-i" and i + 1 < len(rest):
            rule["in_iface"] = rest[i + 1]
            i += 2
        elif tok == "-m" and i + 1 < len(rest):
            i += 2
        elif tok == "!":
            rule["negate_ctstate"] = True
            i += 1
        elif tok == "--ctstate" and i + 1 < len(rest):
            rule["ctstate"] = rest[i + 1]
            i += 2
        elif tok == "-j" and i + 1 < len(rest):
            rule["target"] = rest[i + 1]
            i += 2
        else:
            i += 1
    return table, op, chain, pos, rule


def same(a, b):
    return a == b


def chain_of(state, table, chain):
    return state.setdefault(table, {}).setdefault(chain, [])


def apply_iptables(argv):
    state = load()
    table, op, chain, pos, rule = parse(argv)
    rules = chain_of(state, table, chain)
    if op == "-C":
        return 0 if any(same(existing, rule) for existing in rules) else 1
    if op == "-D":
        if pos is not None:
            index = pos - 1
            if index < 0 or index >= len(rules):
                return 1
            del rules[index]
            save(state)
            return 0
        for i, existing in enumerate(rules):
            if same(existing, rule):
                del rules[i]
                save(state)
                return 0
        return 1
    if op == "-A":
        rules.append(rule)
    elif op == "-I":
        index = 0 if pos is None else pos - 1
        rules.insert(index, rule)
    else:
        print(f"unsupported iptables op {op}", file=sys.stderr)
        return 2
    save(state)
    return 0


def matches(rule, pkt):
    if rule.get("in_iface") and rule["in_iface"] != pkt["in_iface"]:
        return False
    if rule.get("ctstate"):
        states = set(rule["ctstate"].split(","))
        hit = pkt["ctstate"] in states
        if rule.get("negate_ctstate"):
            hit = not hit
        if not hit:
            return False
    return True


def walk(rules, pkt):
    for rule in rules:
        if matches(rule, pkt):
            return rule["target"]
    return "ACCEPT"


def verdict(ctstate):
    state = load()
    pkt = {"in_iface": "wt0", "ctstate": ctstate, "dport": 8081}
    mangle = walk(state.get("mangle", {}).get("PREROUTING", []), pkt)
    if mangle == "DROP":
        return "DROP"
    return walk(state.get("filter", {}).get("INPUT", []), pkt)


def main():
    if len(sys.argv) < 2:
        return 2
    mode = sys.argv[1]
    if mode == "iptables":
        return apply_iptables(sys.argv[2:])
    if mode == "verdict":
        print(verdict(sys.argv[2]))
        return 0
    if mode == "first-input":
        state = load()
        rules = state.get("filter", {}).get("INPUT", [])
        if not rules:
            print("empty")
            return 0
        rule = rules[0]
        ct = rule.get("ctstate") or "-"
        print(f"{rule.get('target')} {ct}")
        return 0
    print(f"unknown mode {mode}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
