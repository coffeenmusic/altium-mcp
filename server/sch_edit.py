"""Checking and encoding edit_schematic's operations for Altium.

Each operation becomes one pipe-delimited line of the spec file the bridge
reads (sch_edit_spec.txt). Coordinates are given in mil or mm, absolute on
the sheet with Altium's origin at the bottom left, and sent in internal
units, so a metric sheet keeps its exact positions.

A point can also name a pin, "U20.VCC" or "U20.3": a wire's points, or "at"
in place of x and y. The pins are read live from the sheet first
(get_schematic_pins) and resolve_pins puts their connection points in.
Because the pins are read once, before any operation runs, a reference to a
part that an earlier operation in the same call moves, places or deletes is
refused: its pins are no longer where they were read.
"""
import copy
import re
from typing import Dict, List, Tuple

COORD_PER = {"mil": 10000, "mm": 10000 / 0.0254}
ROTATIONS = {0: 0, 90: 1, 180: 2, 270: 3}
POWER_STYLES = {"circle": 0, "arrow": 1, "bar": 2, "wave": 3, "power_ground": 4,
                "signal_ground": 5, "earth": 6}
DELETE_KINDS = ("wire", "net_label", "power_port", "junction", "no_erc", "port", "note")
PORT_IO = {"unspecified": 0, "output": 1, "input": 2, "bidirectional": 3}
# Altium's TPortArrowStyle order; ports and sheet entries share it
PORT_STYLES = {"none": 0, "left": 1, "right": 2, "left_right": 3,
               "none_vertical": 4, "top": 5, "bottom": 6, "top_bottom": 7}
SIDES = {"left": 0, "right": 1, "top": 2, "bottom": 3}
LINE_WIDTHS = {"smallest": 0, "small": 1, "medium": 2, "large": 3}
# Operations whose x, y may be given as "at": a pin reference
AT_OPS = ("add_net_label", "add_power_port", "add_junction", "add_no_erc", "add_port")
# Operations that move a part's pins, so a later reference to them is stale
PIN_MOVING_OPS = ("move_component", "delete_component", "place_component", "replace_component")

# op -> (required keys, optional keys)
OPS = {
    "move_component": (("designator",), ("part", "x", "y", "rotation", "mirror")),
    "delete_component": (("designator",), ("part",)),
    "set_parameter": (("designator", "name", "value"), ("part", "visible")),
    "move_text": (("designator", "name"), ("part", "x", "y", "justification", "orientation", "visible")),
    "add_wire": (("points",), ()),
    "add_net_label": (("x", "y", "text"), ("orientation", "justification")),
    "add_power_port": (("x", "y", "text"), ("style", "orientation", "show_net_name")),
    "add_junction": (("x", "y"), ("color",)),
    "add_port": (("x", "y", "name"), ("io_type", "style", "width")),
    "add_no_erc": (("x", "y"), ()),
    "delete_at": (("kind", "x", "y"), ("text",)),
    "edit_sheet_symbol": (("sheet",), ("x", "y", "width", "height", "fill_color", "border_color", "line_width",
                                       "name_x", "name_y", "file_x", "file_y")),
    "edit_sheet_entry": (("sheet", "name"), ("side", "distance", "io_type", "style", "new_name")),
    "move_wire_vertex": (("x", "y", "to_x", "to_y"), ()),
    "move_net_label": (("x", "y"), ("text", "to_x", "to_y", "orientation", "justification", "snap_to_wire_end")),
    "place_component": (("library", "symbol", "designator", "x", "y"),
                        ("rotation", "mirror", "comment",
                         # filled in from a DbLib row by dblib.place_operation
                         "db_library", "db_table", "db_key", "db_description", "db_parameters", "db_footprints")),
    "replace_component": (("designator", "item"), ("part", "workspace", "library", "keep_pin", "dry_run")),
}


class OpError(ValueError):
    pass


def _text(v, what) -> str:
    s = str(v)
    if any(c in s for c in "|\r\n"):
        raise OpError(f"{what} cannot contain '|' or a line break")
    return s


def _flag(v) -> str:
    """-1 keeps the current value, 0/1 sets it."""
    return "-1" if v is None else ("1" if v else "0")


def _int_in(v, lo, hi, what) -> int:
    try:
        n = int(v)
    except (TypeError, ValueError):
        raise OpError(f"{what} must be a whole number")
    if not lo <= n <= hi or n != float(v):
        raise OpError(f"{what} must be {lo}..{hi}")
    return n


def _rotation(v) -> str:
    if v is None:
        return "-1"
    try:
        return str(ROTATIONS[int(v) % 360])
    except (TypeError, ValueError, KeyError):
        raise OpError("rotation is 0, 90, 180 or 270 degrees")


def _colour(v, what) -> str:
    """'#RRGGBB' as Altium stores a colour (0x00BBGGRR); '' keeps it."""
    if v is None:
        return ""
    if isinstance(v, str) and len(v) == 7 and v.startswith("#"):
        try:
            r, g, b = int(v[1:3], 16), int(v[3:5], 16), int(v[5:7], 16)
        except ValueError:
            raise OpError(f"{what} is '#RRGGBB'")
        return str(r + (g << 8) + (b << 16))
    raise OpError(f"{what} is '#RRGGBB'")


def _choice(v, table, what) -> str:
    """A name from table (or its number); '' keeps the value."""
    if v is None:
        return ""
    if isinstance(v, str) and v in table:
        return str(table[v])
    if isinstance(v, int) and v in table.values():
        return str(v)
    raise OpError(f"{what} is one of {', '.join(table)}")


def _is_ref(v) -> bool:
    return isinstance(v, str) and "." in v.strip(".")


def split_part(des: str) -> Tuple[str, int]:
    """("U1", 1) for "U1A", a part of a multi-part component; (des, 0) when
    there is no part letter."""
    m = re.fullmatch(r"(.*\d)([A-Z])", des.upper())
    return (m.group(1), ord(m.group(2)) - 64) if m else (des.upper(), 0)


def _ref_designator(ref: str) -> str:
    return ref.split(".", 1)[0].strip().upper()


def pin_designators(operations: list) -> List[str]:
    """The designators named by pin references in the operations. "U1A"
    also asks for "U1": Altium gives every part of U1 the designator U1."""
    refs = []
    for op in operations or []:
        if not isinstance(op, dict):
            continue
        if op.get("op") == "add_wire" and isinstance(op.get("points"), list):
            refs += [p for p in op["points"] if _is_ref(p)]
        if op.get("op") in AT_OPS and _is_ref(op.get("at")):
            refs.append(op["at"])
    names = set()
    for r in refs:
        des = _ref_designator(r)
        names |= {des, split_part(des)[0]}
    return sorted(names)


def _part_name(p: dict) -> str:
    """U1A for a pin of part 1 of U1."""
    part = int(p.get("part", 0) or 0)
    return str(p.get("designator", "")) + (chr(64 + part) if 0 < part <= 26 else "")


def find_pin(ref: str, pins: List[dict]) -> dict:
    """The pin "U20.VCC" or "U20.3" names: by pin number first, then by name.
    A name several pins share (power pins) must be given by number. "U1A.3"
    is pin 3 of part A of a multi-part U1. A pin common to every part is
    drawn on each placed part, so it needs the part letter."""
    des, _, pin = ref.partition(".")
    des, pin = des.strip().upper(), pin.strip()
    mine = [p for p in pins if str(p.get("designator", "")).upper() == des]
    if not mine:
        base, part = split_part(des)
        if part:
            mine = [p for p in pins if str(p.get("designator", "")).upper() == base
                    and int(p.get("part", 0) or 0) == part]
            if not mine and any(str(p.get("designator", "")).upper() == base for p in pins):
                raise OpError(f"{ref}: part {des[-1]} of {base} is not on the sheet")
    if not mine:
        # In case Altium gives a placed part its letter: "U1.3" on U1A
        mine = [p for p in pins if split_part(str(p.get("designator", "")))[0] == des]
    if not mine:
        raise OpError(f"{ref}: no component {des} on the sheet")
    hit = [p for p in mine if str(p.get("pin", "")).upper() == pin.upper()]
    if not hit:
        hit = [p for p in mine if str(p.get("name", "")).upper() == pin.upper()]
    if len(hit) == 1:
        return hit[0]
    if not hit:
        raise OpError(f"{ref}: {des} has no pin {pin!r}; its pins are "
                      + ", ".join(f"{p['pin']} ({p['name']})" for p in mine))
    parts = sorted({_part_name(p) for p in hit})
    if len({str(p.get("pin", "")) for p in hit}) == 1 and len(parts) == len(hit):
        raise OpError(f"{ref}: pin {hit[0]['pin']} is common to every part of {des} and is drawn "
                      f"on each placed part ({', '.join(parts)}); name the part, e.g. "
                      f"{parts[0]}.{hit[0]['pin']}")
    raise OpError(f"{ref}: {len(hit)} pins of {des} are named {pin!r} ("
                  + ", ".join(str(p["pin"]) for p in hit) + "); give the pin number"
                  + (f" and the part ({', '.join(parts)})" if len(parts) > 1 else ""))


def resolve_pins(operations: list, pins: List[dict], unit: str = "mil") -> Tuple[list, str]:
    """The operations with pin references replaced by the pins' connection
    points in unit; pins come from get_schematic_pins in internal units.
    The pins were read before any operation runs, so a reference to a part
    that an earlier operation moves, places or deletes is an error."""
    scale = COORD_PER.get(unit, COORD_PER["mil"])
    changed = set()

    def xy(ref):
        des = _ref_designator(ref)
        stale = {des, split_part(des)[0]} & changed
        if stale:
            raise OpError(f"{ref}: an earlier operation moves, places or deletes {stale.pop()}, and "
                          "the pins are read before any operation runs; refer to its pins in a "
                          "second edit_schematic call")
        p = find_pin(ref, pins)
        return [round(p["x"] / scale, 6), round(p["y"] / scale, 6)]

    out = []
    for i, op in enumerate(operations or []):
        try:
            op = copy.deepcopy(op)
            if isinstance(op, dict) and op.get("op") == "add_wire" and isinstance(op.get("points"), list):
                op["points"] = [xy(p) if _is_ref(p) else p for p in op["points"]]
            if isinstance(op, dict) and op.get("op") in AT_OPS and "at" in op:
                if not _is_ref(op["at"]):
                    raise OpError("at is a pin reference, e.g. \"U20.VCC\" or \"U20.3\"")
                if "x" in op or "y" in op:
                    raise OpError("give at, or x and y, not both")
                op["x"], op["y"] = xy(op.pop("at"))
            if isinstance(op, dict) and op.get("op") in PIN_MOVING_OPS and op.get("designator") is not None:
                changed.add(str(op["designator"]).strip().upper())
            out.append(op)
        except OpError as e:
            return [], f"operation {i + 1}: {e}"
    return out, ""


def encode_operations(operations: list, unit: str = "mil") -> Tuple[List[str], str]:
    """(spec lines, "") or ([], "operation N: what is wrong")."""
    if unit not in COORD_PER:
        return [], "unit is mil or mm"
    scale = COORD_PER[unit]

    def c(v, what="coordinate"):
        try:
            return str(int(round(float(v) * scale)))
        except (TypeError, ValueError):
            raise OpError(f"{what} must be a number")

    lines = []
    for i, op in enumerate(operations or []):
        try:
            if not isinstance(op, dict) or op.get("op") not in OPS:
                raise OpError(f"'op' must be one of {', '.join(OPS)}")
            kind = op["op"]
            required, optional = OPS[kind]
            if "at" in op:
                raise OpError("'at' names a pin; it is replaced before encoding (pins not resolved)")
            missing = [k for k in required if op.get(k) is None]
            if missing:
                raise OpError(f"{kind} needs {', '.join(missing)}")
            unknown = sorted(set(op) - set(required) - set(optional) - {"op"})
            if unknown:
                raise OpError(f"{kind} does not take {', '.join(unknown)}")
            part = str(_int_in(op.get("part", 0), 0, 255, "part"))

            if kind == "move_component":
                if ("x" in op) != ("y" in op):
                    raise OpError("give both x and y, or neither")
                xy = [c(op["x"]), c(op["y"])] if "x" in op else ["", ""]
                lines.append("|".join(["MOVE", _text(op["designator"], "designator"), part] + xy +
                                      [_rotation(op.get("rotation")), _flag(op.get("mirror"))]))
            elif kind == "delete_component":
                lines.append("|".join(["DELETE", _text(op["designator"], "designator"), part]))
            elif kind == "set_parameter":
                lines.append("|".join(["PARAM", _text(op["designator"], "designator"), part,
                                       _text(op["name"], "name"), _text(op["value"], "value"),
                                       _flag(op.get("visible"))]))
            elif kind == "move_text":
                if ("x" in op) != ("y" in op):
                    raise OpError("give both x and y, or neither")
                xy = [c(op["x"]), c(op["y"])] if "x" in op else ["", ""]
                just = "-1" if op.get("justification") is None else str(
                    _int_in(op["justification"], 0, 8, "justification"))
                orient = "-1" if op.get("orientation") is None else str(
                    _int_in(op["orientation"], 0, 3, "orientation"))
                lines.append("|".join(["TEXT", _text(op["designator"], "designator"), part,
                                       _text(op["name"], "name")] + xy + [just, orient, _flag(op.get("visible"))]))
            elif kind == "add_wire":
                pts = op["points"]
                if not isinstance(pts, list) or len(pts) < 2 or any(len(p) != 2 for p in pts):
                    raise OpError("points is a list of at least two [x, y]")
                lines.append("|".join(["WIRE"] + [c(v) for p in pts for v in p]))
            elif kind == "add_net_label":
                lines.append("|".join(["LABEL", c(op["x"]), c(op["y"]),
                                       str(_int_in(op.get("orientation", 0), 0, 3, "orientation")),
                                       str(_int_in(op.get("justification", 0), 0, 8, "justification")),
                                       _text(op["text"], "text")]))
            elif kind == "add_power_port":
                style = op.get("style", "bar")
                style = POWER_STYLES.get(style, style) if isinstance(style, str) else style
                style = _int_in(style, 0, 10, f"style (or one of {', '.join(POWER_STYLES)})")
                lines.append("|".join(["POWER", c(op["x"]), c(op["y"]),
                                       str(_int_in(op.get("orientation", 1), 0, 3, "orientation")), str(style),
                                       "1" if op.get("show_net_name", True) else "0", _text(op["text"], "text")]))
            elif kind == "add_port":
                io = op.get("io_type", "unspecified")
                io = PORT_IO.get(io, io) if isinstance(io, str) else io
                io = _int_in(io, 0, 3, f"io_type (or one of {', '.join(PORT_IO)})")
                style = op.get("style", "right")
                style = PORT_STYLES.get(style, style) if isinstance(style, str) else style
                style = _int_in(style, 0, 7, f"style (or one of {', '.join(PORT_STYLES)})")
                width = op.get("width", 0) or 0
                if not isinstance(width, (int, float)) or width < 0:
                    raise OpError("width must be a positive number (0: Altium sizes it to the name)")
                lines.append("|".join(["PORT", c(op["x"]), c(op["y"]), str(io), str(style),
                                       c(width), _text(op["name"], "name")]))
            elif kind in ("add_junction", "add_no_erc"):
                fields = ["JUNCTION" if kind == "add_junction" else "NOERC", c(op["x"]), c(op["y"])]
                if op.get("color") is not None:
                    fields.append(_colour(op["color"], "color"))
                lines.append("|".join(fields))
            elif kind == "edit_sheet_symbol":
                def opt(k, what="coordinate"):
                    return "" if op.get(k) is None else c(op[k], what)
                for a, b in (("name_x", "name_y"), ("file_x", "file_y"), ("x", "y")):
                    if (op.get(a) is None) != (op.get(b) is None):
                        raise OpError(f"give {a} and {b} together")
                for k in ("width", "height"):
                    if op.get(k) is not None and not (isinstance(op[k], (int, float)) and op[k] > 0):
                        raise OpError(f"{k} must be a positive number")
                lines.append("|".join(["SHEETSYM", _text(op["sheet"], "sheet"), opt("x"), opt("y"),
                                       opt("width", "width"), opt("height", "height"),
                                       _colour(op.get("fill_color"), "fill_color"),
                                       _colour(op.get("border_color"), "border_color"),
                                       _choice(op.get("line_width"), LINE_WIDTHS, "line_width"),
                                       opt("name_x"), opt("name_y"), opt("file_x"), opt("file_y")]))
            elif kind == "edit_sheet_entry":
                distance = op.get("distance")
                if distance is not None and not (isinstance(distance, (int, float)) and distance >= 0):
                    raise OpError("distance (from the symbol's top edge, or its left edge on the top and bottom "
                                  "sides) must be 0 or more")
                io = op.get("io_type")
                lines.append("|".join(["SHEETENTRY", _text(op["sheet"], "sheet"), _text(op["name"], "name"),
                                       _choice(op.get("side"), SIDES, "side"),
                                       "" if distance is None else c(distance, "distance"),
                                       _choice(io, PORT_IO, "io_type"),
                                       _choice(op.get("style"), PORT_STYLES, "style"),
                                       _text(op.get("new_name") or "", "new_name")]))
            elif kind == "move_wire_vertex":
                lines.append("|".join(["WIREVTX", c(op["x"]), c(op["y"]), c(op["to_x"]), c(op["to_y"])]))
            elif kind == "move_net_label":
                if (op.get("to_x") is None) != (op.get("to_y") is None):
                    raise OpError("give to_x and to_y together")
                snap = op.get("snap_to_wire_end")
                if snap is True:
                    snap = 100 if unit == "mil" else 2.54
                if snap not in (None, False) and not (isinstance(snap, (int, float)) and snap > 0):
                    raise OpError("snap_to_wire_end is true or a search radius")
                lines.append("|".join([
                    "LABELMOVE", c(op["x"]), c(op["y"]), _text(op.get("text") or "", "text"),
                    "" if op.get("to_x") is None else c(op["to_x"]), "" if op.get("to_y") is None else c(op["to_y"]),
                    "" if op.get("orientation") is None else str(_int_in(op["orientation"], 0, 3, "orientation")),
                    "" if op.get("justification") is None else str(_int_in(op["justification"], 0, 8, "justification")),
                    c(snap, "snap_to_wire_end") if snap else ""]))
            elif kind == "delete_at":
                if op["kind"] not in DELETE_KINDS:
                    raise OpError(f"kind is one of {', '.join(DELETE_KINDS)}")
                lines.append("|".join(["DELETE_AT", op["kind"], c(op["x"]), c(op["y"]),
                                       _text(op.get("text", ""), "text")]))
            elif kind == "place_component":
                lib = _text(op["library"], "library")
                if not lib.lower().endswith(".schlib"):
                    raise OpError("library must be the full path of a .SchLib file")
                fields = ["PLACE", _text(op["designator"], "designator"), lib,
                          _text(op["symbol"], "symbol"), c(op["x"]), c(op["y"]),
                          _rotation(op.get("rotation", 0)), "1" if op.get("mirror") else "0",
                          _text(op.get("comment", ""), "comment")]
                if op.get("db_library"):
                    # DB|library|table|key|description|n|name|visible|value...|m|footprint...
                    params = op.get("db_parameters") or []
                    fields += ["DB", _text(op["db_library"], "db_library"), _text(op["db_table"], "db_table"),
                               _text(op["db_key"], "db_key"), _text(op.get("db_description", ""), "description"),
                               str(len(params))]
                    for name, value, visible in params:
                        fields += [_text(name, "parameter name"), "1" if visible else "0",
                                   _text(value, f"value of {name}")]
                    footprints = op.get("db_footprints") or []
                    fields += [str(len(footprints))] + [_text(f, "footprint") for f in footprints]
                lines.append("|".join(fields))
            elif kind == "replace_component":
                if not str(op["item"]).strip():
                    raise OpError("item is the workspace item revision to place, e.g. CMP-0001-1")
                keep = op.get("keep_pin")
                lib = _text(op.get("library") or "", "library")
                if lib and op.get("workspace"):
                    raise OpError("give library (a .SchLib file) or workspace, not both")
                if lib and not lib.lower().endswith(".schlib"):
                    raise OpError("library must be the full path of a .SchLib file")
                lines.append("|".join(["REPLACE", _text(op["designator"], "designator"), part,
                                       _text(op.get("workspace") or "", "workspace"), _text(op["item"], "item"),
                                       "" if keep is None else _text(str(keep), "keep_pin"),
                                       "1" if op.get("dry_run") else "0", lib]))
        except OpError as e:
            return [], f"operation {i + 1}: {e}"
    if not lines:
        return [], "operations is empty"
    return lines, ""


def _boxes_overlap(a: dict, b: dict) -> bool:
    return a["left"] < b["right"] and b["left"] < a["right"] and a["bottom"] < b["top"] and b["bottom"] < a["top"]


# What became of the wire at each pin that moved: its end followed; the pin
# left it; the pin is on it still, the stub under the pin removed, or the
# wire kept as it was
WIRE_LISTS = ("wires_moved", "wires_not_moved", "wires_removed", "wires_kept")


def replace_report(detail: dict, unit: str = "mil") -> dict:
    """A replace_component detail from the bridge, for the caller.

    Coordinates come in internal units and go out in `unit`. Added:
    pin_spacing, the distance between each two pins before and after, which
    rotation and mirroring do not change, so it is right in a dry run of a
    mirrored part too; and overlapping_texts, the pairs of shown texts whose
    boxes overlap (the new item's comment over one of its shown parameters,
    say); not for a mirrored part in a dry run, which is not mirrored yet, and
    whose wire lists are null: not known.
    """
    scale = COORD_PER[unit]

    def u(v):
        return round(v / scale, 3)

    out = {k: v for k, v in detail.items() if k not in ("pins", *WIRE_LISTS, "shown_texts")}
    if "new_footprints" in out:
        out["new_footprints"] = [f for f in str(out["new_footprints"]).split(",") if f]
    pins = detail.get("pins") or []
    final = detail.get("positions_final", True)
    # A mirrored part in a dry run is not mirrored yet: its pin positions and
    # directions are not the ones a real run gives, so they are left out
    out["pins"] = [{"pin": p["pin"], "name": p["name"], "new_name": p["new_name"],
                    "old": [u(p["old_x"]), u(p["old_y"])],
                    "new": [u(p["new_x"]), u(p["new_y"])] if final else None,
                    "direction_changed": p["old_direction"] != p["new_direction"] if final else None}
                   for p in pins]
    if not final:
        out["note"] = ("mirrored part in a dry run: only pin_spacing is exact; the new positions "
                       "and the wires are known after a real run")
    spacing = []
    for i, a in enumerate(pins):
        for b in pins[i + 1:]:
            old = ((a["old_x"] - b["old_x"]) ** 2 + (a["old_y"] - b["old_y"]) ** 2) ** 0.5
            new = ((a["new_x"] - b["new_x"]) ** 2 + (a["new_y"] - b["new_y"]) ** 2) ** 0.5
            spacing.append({"pins": [a["pin"], b["pin"]], "old": u(old), "new": u(new)})
    out["pin_spacing"] = spacing
    out["spacing_changed"] = any(abs(s["old"] - s["new"]) > 1e-6 for s in spacing)
    for key in WIRE_LISTS:
        out[key] = [dict({k: v for k, v in w.items() if k not in ("from_x", "from_y", "to_x", "to_y")},
                         **{"from": [u(w["from_x"]), u(w["from_y"])], "to": [u(w["to_x"]), u(w["to_y"])]})
                    for w in detail.get(key) or []] if final else None
    texts = detail.get("shown_texts") or []
    out["shown_texts"] = [{"name": t["name"], "text": t["text"],
                           "box": [u(t["left"]), u(t["bottom"]), u(t["right"]), u(t["top"])]} for t in texts]
    warnings = []
    if out["wires_not_moved"] and out.get("positions_final"):
        warnings.append("pins " + ", ".join(w["pin"] for w in out["wires_not_moved"]) +
                        (" would move" if detail.get("dry_run") else " moved") +
                        " without their wires (see wires_not_moved): the nets there are open until they "
                        "are reconnected. Check with compare_netlist")
    if detail.get("pins_pointing_another_way"):
        warnings.append(f"pins {detail['pins_pointing_another_way']} point another way than before: wires may "
                        f"now meet the body. Check with compare_netlist, and with render_sheet once saved")
    if detail.get("mirrored_as_before") is False:
        warnings.append("the new part is not mirrored as the old one was. Check with render_sheet once saved")
    uid = detail.get("unique_id")
    if isinstance(uid, dict) and uid.get("kept") is False:
        warnings.append(f"Altium gave the new part the unique ID {uid.get('new')} instead of {uid.get('old')}. "
                        f"Design > Update PCB then reports that it failed to match the part by its unique ID; "
                        f"Automatically Create Component Links links it by its designator. Check the board "
                        f"part and, if the project has variants, this part's variant entries after the update")
    if warnings:
        out["warnings"] = warnings
    if final:
        out["overlapping_texts"] = [[a["name"], b["name"]] for i, a in enumerate(texts) for b in texts[i + 1:]
                                    if _boxes_overlap(a, b)]
    return out


def wire_vertex_report(detail: dict, unit: str = "mil") -> dict:
    """A move_wire_vertex detail from the bridge (only sent when a segment now
    runs at a slant), in `unit`, with the warning."""
    scale = COORD_PER[unit]
    at = [round(detail["x"] / scale, 3), round(detail["y"] / scale, 3)]
    to = [round(detail["to_x"] / scale, 3), round(detail["to_y"] / scale, 3)]
    return {"op": "move_wire_vertex", "from": at, "to": to,
            "warning": "a segment at the moved vertex now runs at a slant: the vertex was a corner or end "
                       "whose neighbouring vertex is not in line with the new place. To shorten a wire to "
                       "its corner, move the end onto the corner's line, or delete the segment"}
