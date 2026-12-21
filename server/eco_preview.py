"""What Design > Update PCB would change, worked out from the compiled project
and the board without running it.

Pure Python, unit-tested in tests/test_eco_preview.py. The bridge commands
get_eco_source and get_eco_target (other_utils.pas) supply both sides as
'|'-separated strings.

Matching follows the comparator's defaults: a schematic component matches
the board component whose source unique id is its unique id (the sheet-symbol
path plus the component's id), and a net matches by its pins, so a net whose
pins all stay together under another name is a rename. Rooms and classes
match by name. A schematic pin is compared on the pads its footprint
model's pin map names (parse_pin_map); a part whose map cannot be read is
listed in pin_map_not_compared and its pins are left out.

A variant's alternate part is compiled as a second component, under its
original's id with '@<variant>' added. When its footprint differs the board
keeps it as a component of its own under that id; when it is the same, the
board has one component for both, under the original's id, with the
alternate's values. So an alternate is matched by its own id when the board
has it, and otherwise a board component that equals either its original or
the alternate is no change. An alternate is never added on its own (checked
against AD25's Update PCB).

The project's own options are followed (parse_project_options): a kind the
comparator ignores (Project Options > Comparator) or the ECO does not
generate (Project Options > ECO Generation) is left out, and so are classes
and rooms the project does not generate (Project Options > Class
Generation). What was left out is counted in skipped_by_project_options.
Not modelled: the comparator's partial net matching (MinPercent/MinMatch).

Not compared at all (NOT_COMPARED): net class members (net classes match by
name only), component parameters, differential pairs, rules from parameter
sets, and room scope and members (rooms match by name only). No differences
here means none of the kinds compared, not that an Update PCB would change
nothing.
"""

import ntpath
import re
from collections import defaultdict
from typing import Dict, List, Optional, Set, Tuple

# Each kind of change: the comparator's difference kind and the ECO's
# modification kinds that make it. The .PrjPcb keeps one switch per kind as
# Type<n> under [Difference Levels] (0 = ignore the difference) and
# [Modification Levels] (0 = do not generate the change order), n being the
# kind's position in Altium's TDifferenceKind / TModificationKind plus one.
# Later Altium versions add kinds at the end, so these stay put.
KIND_OPTIONS = {
    "add_components": (2, (14,)),                     # ExtraComponent; AddComponent
    "remove_components": (2, (8,)),                   # ExtraComponent; RemoveComponent
    "change_designators": (14, (11,)),                # ComponentDesignator; ChangeComponentDesignator
    "change_footprints": (15, (9,)),                  # ComponentFootprint; ChangeComponentFootPrint
    "change_comments": (16, (10,)),                   # ComponentComment; ChangeComponentComment
    "add_nets": (3, (16,)),                           # ExtraNet; AddNet
    "remove_nets": (3, (7,)),                         # ExtraNet; RemoveNet
    "rename_nets": (18, (15,)),                       # NetName; ChangeNetName
    "change_pin_nets": (4, (17, 2)),                  # ExtraNode; AddNode, RemoveNode
    "add_component_classes": (5, (27,)),              # ExtraComponentClass; AddComponentClass
    "remove_component_classes": (5, (18,)),           # ExtraComponentClass; RemoveComponentClass
    "change_component_class_members": (8, (31, 3)),   # ExtraComponentClassMember; Add/RemoveComponentClassMember
    "add_net_classes": (6, (28,)),                    # ExtraNetClass; AddNetClass
    "remove_net_classes": (6, (19,)),                 # ExtraNetClass; RemoveNetClass
    "add_rooms": (12, (36,)),                         # ExtraRoomDefinition; AddRoom
    "remove_rooms": (12, (34,)),                      # ExtraRoomDefinition; RemoveRoom
}
ADD_NODE, REMOVE_NODE = 17, 2


def _ini(text: str) -> Dict[str, Dict[str, str]]:
    """The sections of a .PrjPcb, names and keys lower-cased."""
    sections: Dict[str, Dict[str, str]] = {}
    current = None
    for line in text.splitlines():
        line = line.strip().lstrip("\ufeff")
        if line.startswith("[") and line.endswith("]"):
            current = sections.setdefault(line[1:-1].strip().lower(), {})
        elif current is not None and "=" in line:
            key, value = line.split("=", 1)
            current[key.strip().lower()] = value.strip()
    return sections


def parse_project_options(text: str) -> dict:
    """The options of a .PrjPcb (its text) that decide what Update PCB changes.

    A key that is missing counts as on, so a project file without these
    sections leaves every difference in.
    """
    s = _ini(text)

    def switched_off(section: str) -> Set[int]:
        return {int(k[4:]) for k, v in s.get(section, {}).items()
                if k.startswith("type") and k[4:].isdigit() and v == "0"}

    def on(section: str, key: str) -> bool:
        return s.get(section, {}).get(key, "1") != "0"

    sheets = {}                                       # sheet file name -> what it generates
    for name, sec in s.items():
        path = sec.get("documentpath", "")
        if name.startswith("document") and path.lower().endswith(".schdoc"):
            sheets[ntpath.basename(path).lower()] = {
                "component_classes": sec.get("classgenccautoenabled", "1") != "0",
                "rooms": sec.get("classgenccautoroomenabled", "1") != "0",
                "net_classes": sec.get("classgenncautoscope", "").lower() != "none"}
    return {
        "single_pin_nets": s.get("design", {}).get("netlistsinglepinnets", "0") == "1",
        "ignored_differences": switched_off("difference levels"),
        "skipped_modifications": switched_off("modification levels"),
        "sheets": sheets,
        "manual_component_classes": on("prjclassgen", "compclassmanualenabled"),
        "manual_rooms": on("prjclassgen", "compclassmanualroomenabled"),
        "other_net_classes": any(on("prjclassgen", k) for k in (
            "netclassautobusenabled", "netclassautocompenabled", "netclassautonamedharnessenabled",
            "netclassmanualenabled")),
    }


def _split(item: str, n: int) -> List[str]:
    parts = item.split("|")
    if len(parts) > n:                 # the last field may hold '|' (comments, descriptors)
        parts = parts[:n - 1] + ["|".join(parts[n - 1:])]
    return parts + [""] * (n - len(parts))


def _members(text: str) -> List[str]:
    return [m for m in text.split(",") if m]


def _auto_net(net: str, designator: str, pin: str) -> bool:
    """Whether net is the name Altium gives an unconnected pin."""
    return net.lower() == f"net{designator}_{pin}".lower()


_MAP_ENTRY = re.compile(r"\(\s*([^:()]+?)\s*:\s*([^()]*?)\s*\)")


def parse_pin_map(text: str) -> Optional[Dict[str, List[str]]]:
    """A footprint model's pin map as Altium writes it, "(1:2),(2:1)" or
    "(G:1,3,4,5,7,8)": schematic pin (lower case) -> its pads (lower case).
    A pin it does not name goes to the pad of its own number. {} for no map;
    None when the text cannot be read as a map."""
    text = (text or "").strip()
    if not text:
        return {}
    out = {}
    for m in _MAP_ENTRY.finditer(text):
        pads = [p.strip().lower() for p in m.group(2).split(",") if p.strip()]
        if not pads:
            return None
        out[m.group(1).lower()] = pads
    if not out or _MAP_ENTRY.sub("", text).strip(" ,"):
        return None
    return out


def parse_source(data: dict) -> dict:
    comps = {}
    for item in data.get("components", []):
        uid, des, fp, comment = _split(item, 4)
        comps[uid.lower()] = {"unique_id": uid, "designator": des, "footprint": fp, "comment": comment}
    pins = {}
    for item in data.get("pins", []):
        des, pin, net = _split(item, 3)
        key = (des.lower(), pin.lower())
        # A pin every part of a multi-part component has (power pins) is
        # listed once per part; the copies left unconnected get an auto net
        # (Net<designator>_<pin>), so a real net wins
        if key in pins and pins[key] and not _auto_net(pins[key], *key):
            continue
        pins[key] = net
    classes = []
    for item in data.get("component_classes", []):
        name, sheet, members = _split(item, 3)
        classes.append({"name": name, "sheet": sheet, "members": _members(members)})
    rooms = [dict(zip(("name", "descriptor"), _split(i, 2))) for i in data.get("rooms", [])]
    net_classes = [{"name": n, "members": _members(m)} for n, m in (_split(i, 2) for i in data.get("net_classes", []))]
    # designator|pin map of its current footprint model, for parts that have one
    pin_maps = {des.lower(): text for des, text in (_split(i, 2) for i in data.get("pin_maps", []))}
    return {"components": comps, "pins": pins, "component_classes": classes, "rooms": rooms,
            "net_classes": net_classes, "pin_maps": pin_maps}


def parse_target(data: dict) -> dict:
    comps = {}
    unlinked = []
    for item in data.get("components", []):
        uid, des, fp, comment = _split(item, 4)
        c = {"unique_id": uid, "designator": des, "footprint": fp, "comment": comment}
        if uid:
            comps[uid.lower()] = c
        else:
            unlinked.append(c)
    pads = {}
    for item in data.get("pads", []):
        des, pad, net = _split(item, 3)
        pads.setdefault((des.lower(), pad.lower()), net)
    return {"components": comps, "unlinked": unlinked, "pads": pads,
            "component_classes": [{"name": n, "members": _members(m)}
                                  for n, m in (_split(i, 2) for i in data.get("component_classes", []))],
            "net_classes": [{"name": n, "members": _members(m)}
                            for n, m in (_split(i, 2) for i in data.get("net_classes", []))],
            "rooms": [dict(zip(("name", "scope"), _split(i, 2))) for i in data.get("rooms", [])]}


def _nets(pin_nets: Dict[Tuple[str, str], str]) -> Dict[str, Set[Tuple[str, str]]]:
    out = defaultdict(set)
    for key, net in pin_nets.items():
        if net:
            out[net].add(key)
    return out


def _apply_options(out: dict, source: dict, options: dict) -> List[dict]:
    """Take out of out what the project's options keep the ECO from doing;
    return what was taken out, per kind with the reason."""
    skipped = []

    def drop(kind: str, keep, reason: str):
        before = len(out[kind])
        out[kind] = [e for e in out[kind] if keep(e)]
        if len(out[kind]) < before:
            skipped.append({"kind": kind, "count": before - len(out[kind]), "reason": reason})

    # Class Generation. A class (or room) from a sheet that generates none
    # is not added and its members are not changed; when the project
    # generates no component classes (rooms, net classes) at all, the ECO
    # neither adds nor removes any
    sheets = options["sheets"]

    def sheet_on(sheet: str, what: str) -> bool:
        return sheets.get(ntpath.basename(sheet).lower(), {}).get(what, True)

    manual_cc = options["manual_component_classes"]
    manual_rooms = manual_cc and options["manual_rooms"]
    cc_on = manual_cc or not sheets or any(v["component_classes"] for v in sheets.values())
    rooms_on = manual_rooms or not sheets or any(v["component_classes"] and v["rooms"] for v in sheets.values())
    nc_on = options["other_net_classes"] or not sheets or any(v["net_classes"] for v in sheets.values())
    class_sheet = {}                                  # class name -> sheet that makes it
    for c in source["component_classes"]:
        class_sheet.setdefault(c["name"].lower(), c["sheet"])

    def class_on(name: str) -> bool:
        sheet = class_sheet.get(name.lower())
        return sheet is None or manual_cc or sheet_on(sheet, "component_classes")

    def room_on(name: str) -> bool:
        sheet = class_sheet.get(name.lower())
        if sheet is None:
            return True
        return manual_rooms or (sheet_on(sheet, "component_classes") and sheet_on(sheet, "rooms"))

    gen = "Project Options > Class Generation"
    for kind in ("add_component_classes", "remove_component_classes", "change_component_class_members"):
        if not cc_on:
            drop(kind, lambda e: False, f"the project generates no component classes ({gen})")
        elif kind != "remove_component_classes":
            drop(kind, lambda e: class_on(e["name"]), f"the class's sheet generates no component class ({gen})")
    for kind in ("add_rooms", "remove_rooms"):
        if not rooms_on:
            drop(kind, lambda e: False, f"the project generates no rooms ({gen})")
    drop("add_rooms", room_on, f"the room's sheet generates no room ({gen})")
    for kind in ("add_net_classes", "remove_net_classes"):
        if not nc_on:
            drop(kind, lambda e: False, f"the project generates no net classes ({gen})")

    # Comparator and ECO Generation
    ignored, not_made = options["ignored_differences"], options["skipped_modifications"]
    for kind, (difference, modifications) in KIND_OPTIONS.items():
        if difference in ignored:
            drop(kind, lambda e: False, "the comparator ignores this kind (Project Options > Comparator)")
        elif all(m in not_made for m in modifications):
            drop(kind, lambda e: False, "no change order is generated for it (Project Options > ECO Generation)")
    # A pin joining a net is an Add Node; a pin left on no net, a Remove Node
    drop("change_pin_nets", lambda e: (REMOVE_NODE if e["to"] == "" else ADD_NODE) not in not_made,
         "no change order is generated for it (Project Options > ECO Generation)")
    return skipped


def compare(source: dict, target: dict, single_pin_nets: bool = False, options: Optional[dict] = None) -> dict:
    """The differences, grouped as the ECO dialog groups its actions.

    single_pin_nets is the project's "Netlist single pin nets" option: off
    (the default), a pin alone on an auto-named net (NetR1_1, as every
    unconnected pin gets) counts as on no net: the ECO does not make that
    net, and takes the pin off a board net it is on. A named one-pin net (a
    net label on a lone pin) is made, with its pin; Altium lists that as
    Add Nets only, so a pin that joins such a new net from no net is not
    listed again in change_pin_nets. Board components with no
    schematic link (logos, title blocks) are left alone; they are listed as
    board_only_components. Both checked against Altium AD25's own
    Engineering Change Order.

    options (from parse_project_options) leaves out what the project's
    comparator, ECO generation and class generation options keep the ECO
    from doing; skipped_by_project_options counts it. Without options every
    difference is listed.
    """
    sc, tc = source["components"], target["components"]
    # The alternates of a variant ('<original id>@<variant>') by original id
    alternates = defaultdict(list)
    for uid, s in sc.items():
        if "@" in uid:
            alternates[uid.split("@", 1)[0]].append(s)
    out = {k: [] for k in ("add_components", "remove_components", "change_designators", "change_footprints",
                           "change_comments", "add_nets", "remove_nets", "rename_nets", "change_pin_nets",
                           "add_component_classes", "remove_component_classes", "change_component_class_members",
                           "add_net_classes", "remove_net_classes", "add_rooms", "remove_rooms",
                           "duplicate_component_classes", "board_only_components", "pin_map_not_compared")}

    # Components, matched by unique id. The parts of a multi-part component
    # (U1A, U1B) are one board component: a part whose sibling (same
    # designator) is matched is not an addition, and a new multi-part
    # component is added once
    matched = {s["designator"].lower() for uid, s in sc.items() if uid in tc}
    added = set()
    sch_to_pcb = {}                                   # schematic designator -> board designator
    for uid, s in sc.items():
        t = tc.get(uid)
        if t is None and "@" in uid:
            continue                                  # an alternate the board has no part of its own for
        # The board's one component for an original and its same-footprint
        # alternate may hold either one's values
        shared = [a for a in alternates.get(uid, []) if a["unique_id"].lower() not in tc]
        if t is not None and any(a["footprint"].lower() == t["footprint"].lower()
                                 and a["comment"] == t["comment"] for a in shared):
            s = dict(s, footprint=t["footprint"], comment=t["comment"])
        if t is None:
            des = s["designator"].lower()
            if des in matched:
                continue
            if "?" not in des:                        # unannotated parts are each their own
                if des in added:
                    continue
                added.add(des)
            out["add_components"].append({"designator": s["designator"], "footprint": s["footprint"],
                                          "comment": s["comment"]})
            continue
        sch_to_pcb[s["designator"].lower()] = t["designator"]
        if s["designator"].lower() != t["designator"].lower():
            out["change_designators"].append({"from": t["designator"], "to": s["designator"]})
        if s["footprint"].lower() != t["footprint"].lower():
            out["change_footprints"].append({"designator": s["designator"], "from": t["footprint"],
                                             "to": s["footprint"]})
        if s["comment"] != t["comment"]:
            out["change_comments"].append({"designator": s["designator"], "from": t["comment"],
                                           "to": s["comment"]})
    for uid, t in tc.items():
        if uid not in sc:
            out["remove_components"].append({"designator": t["designator"], "footprint": t["footprint"],
                                             "reason": "not in the schematic"})
    for t in target["unlinked"]:
        out["board_only_components"].append({"designator": t["designator"], "footprint": t["footprint"]})

    # Nets, over the pins of matched components, keyed by board designator
    linked = {d.lower() for d in sch_to_pcb.values()}
    all_pins = source["pins"]
    solo_named = set()                                # named one-pin nets
    if not single_pin_nets:
        # A pin alone on an auto-named net (Net<designator>_<pin>, as every
        # unconnected pin gets) counts as on no net: the ECO does not make
        # the net, and takes the pin off a board net it is on. A named
        # one-pin net is made, with its pin (checked live: the pad ends up
        # on it)
        sizes = defaultdict(int)
        for n in all_pins.values():
            sizes[n] += 1
        solo_named = {n for (d, p), n in all_pins.items() if n and sizes[n] == 1 and not _auto_net(n, d, p)}
        all_pins = {k: (n if sizes[n] > 1 or n in solo_named else "") for k, n in all_pins.items()}
    # A pin goes to the pads its footprint model's pin map names (one pin
    # may go to several); a part whose map cannot be read is not compared
    unread = set()
    on_pads = {}
    for (d, p), n in all_pins.items():
        pin_map = parse_pin_map(source.get("pin_maps", {}).get(d, ""))
        if pin_map is None:
            unread.add(d)
            continue
        for pad in pin_map.get(p, [p]):
            on_pads[(d, pad)] = n
    all_pins = on_pads
    out["pin_map_not_compared"] = sorted(source["components"][uid]["designator"] for uid in source["components"]
                                         if source["components"][uid]["designator"].lower() in unread
                                         and "@" not in uid)
    unread_pcb = {sch_to_pcb[d].lower() for d in unread if d in sch_to_pcb}
    pcb_names = {n for n in target["pads"].values() if n}
    sch_pins = {(sch_to_pcb[d].lower(), p): n for (d, p), n in all_pins.items() if d in sch_to_pcb}
    pcb_pins = {k: n for k, n in target["pads"].items() if k[0] in linked and k[0] not in unread_pcb}
    sn, pn = _nets(sch_pins), _nets(pcb_pins)
    by_members = {frozenset(m): name for name, m in pn.items()}
    renamed = {}                                      # board name -> schematic name
    for name, members in sn.items():
        if name in pn:
            continue
        old = by_members.get(frozenset(members))
        if old and old not in sn:
            renamed[old] = name
            out["rename_nets"].append({"from": old, "to": name})
    mapped = {k: renamed.get(n, n) for k, n in pcb_pins.items()}
    for key in sorted(set(sch_pins) | set(mapped)):
        s_net, p_net = sch_pins.get(key, ""), mapped.get(key, "")
        if key not in sch_pins and key in pcb_pins:
            continue                                  # a pad with no schematic pin (mechanical, shield)
        if s_net in solo_named and s_net not in pcb_names and not p_net:
            continue                                  # Altium lists it as Add Nets only
        if s_net != p_net:
            out["change_pin_nets"].append({"pin": f"{key[0].upper()}-{key[1].upper()}",
                                           "from": pcb_pins.get(key, ""), "to": s_net})
    # Nets by name over every part, so a net on parts still to be added, or
    # only on parts that go, counts too
    new_names = set(renamed.values())
    sch_names = {n for n in all_pins.values() if n}
    out["add_nets"] = sorted(n for n in sch_names if n not in pcb_names and n not in new_names)
    out["remove_nets"] = sorted(n for n in pcb_names if n not in sch_names and n not in renamed)

    # Component classes and rooms, by name
    seen = defaultdict(list)
    for c in source["component_classes"]:
        seen[c["name"].lower()].append(c)
    pcb_classes = {}                                  # a board can hold one name twice too
    for c in target["component_classes"]:
        kept = pcb_classes.setdefault(c["name"].lower(), {"name": c["name"], "members": [], "copies": 0})
        kept["members"] += c["members"]
        kept["copies"] += 1
    for name, group in seen.items():
        s = group[0]
        t = pcb_classes.get(name)
        if len(group) > 1:
            # Which sheet's class Altium keeps is not visible from here, so
            # no member changes are claimed for it
            out["duplicate_component_classes"].append({
                "name": s["name"],
                "sheet_members": {g["sheet"]: len(g["members"]) for g in group},
                "board_members": len(set(m.lower() for m in t["members"])) if t else None,
                "board_copies": t["copies"] if t else 0,
                "note": "Several sheets make a class of this name, so compiling warns \"Class already exists\" "
                        "and only one of them is kept. The usual cause is one sheet symbol whose File Name "
                        "lists several sheets (a multi-file sheet symbol): every sheet makes the class "
                        "again. The update may then change this class's members unexpectedly; give the "
                        "sheets their own sheet symbols, or turn off component class generation for all "
                        "but one of them (Project Options > Class Generation), if the class matters."})
            if t is not None:
                continue
        if t is None:
            out["add_component_classes"].append({"name": s["name"], "sheet": s["sheet"],
                                                 "members": len(s["members"])})
            continue
        want = {sch_to_pcb.get(m.lower(), m).lower() for m in s["members"]}
        have = {m.lower() for m in t["members"]}
        if want != have:
            out["change_component_class_members"].append({
                "name": s["name"], "add": sorted(m.upper() for m in want - have),
                "remove": sorted(m.upper() for m in have - want)})
    for name, t in pcb_classes.items():
        if name not in seen:
            out["remove_component_classes"].append({"name": t["name"], "members": len(t["members"])})
    sch_nc = {c["name"].lower() for c in source["net_classes"]}
    pcb_nc = {c["name"].lower(): c["name"] for c in target["net_classes"]}
    out["add_net_classes"] = sorted(c["name"] for c in source["net_classes"] if c["name"].lower() not in pcb_nc)
    out["remove_net_classes"] = sorted(n for k, n in pcb_nc.items() if k not in sch_nc)
    sch_rooms = {r["name"].lower() for r in source["rooms"]}
    pcb_rooms = {r["name"].lower(): r for r in target["rooms"]}
    out["add_rooms"] = sorted(r["name"] for r in source["rooms"] if r["name"].lower() not in pcb_rooms)
    out["remove_rooms"] = [{"name": r["name"], "scope": r["scope"]}
                           for k, r in sorted(pcb_rooms.items()) if k not in sch_rooms]
    out["skipped_by_project_options"] = _apply_options(out, source, options) if options else []
    return out


# Listed for information: what the ECO leaves alone or the project's options keep it from doing
INFO_KINDS = ("board_only_components", "skipped_by_project_options", "pin_map_not_compared")

# What an Update PCB can change that compare() does not look at
NOT_COMPARED = ("net class members", "component parameters", "differential pairs",
                "rules from parameter sets", "room scope and members")


def no_differences_note() -> str:
    """The note for an empty summary: it covers only what was compared."""
    return ("No differences of the kinds compared. Not compared: " + ", ".join(NOT_COMPARED) +
            "; an Update PCB may still change those.")


def summary(diff: dict) -> Dict[str, int]:
    """Count per kind of change; information-only kinds left out."""
    return {k: len(v) for k, v in diff.items() if v and k not in INFO_KINDS}


def limit(diff: dict, n: int) -> Tuple[dict, List[str]]:
    """The differences with each list cut to n entries, and which were cut."""
    cut = [k for k, v in diff.items() if len(v) > n]
    return {k: v[:n] for k, v in diff.items() if v}, cut
