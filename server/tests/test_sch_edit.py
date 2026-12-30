"""Unit tests for sch_edit (pure Python, no Altium needed).

Run from server/:  python -m unittest tests.test_sch_edit -v
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from sch_edit import (OpError, encode_operations, find_pin, pin_designators, replace_report,  # noqa: E402
                      resolve_pins, wire_vertex_report)


def one(op, unit="mil"):
    lines, err = encode_operations([op], unit)
    if err:
        raise AssertionError(err)
    return lines[0]


class EncodeTest(unittest.TestCase):
    def test_units(self):
        self.assertEqual(one({"op": "add_junction", "x": 100, "y": 2.5}), "JUNCTION|1000000|25000")
        # 1 mm is 39.37 mil: kept exact in internal units
        self.assertEqual(one({"op": "add_junction", "x": 1, "y": 25.4}, "mm"), "JUNCTION|393701|10000000")

    def test_junction_colour(self):
        # '#RRGGBB' -> Altium's 0x00BBGGRR; navy 000080 is 8388608
        self.assertEqual(one({"op": "add_junction", "x": 0, "y": 0, "color": "#000080"}), "JUNCTION|0|0|8388608")
        with self.assertRaisesRegex(AssertionError, "color is '#RRGGBB'"):
            one({"op": "add_junction", "x": 0, "y": 0, "color": "navy"})

    def test_move_component_keeps_what_is_not_given(self):
        self.assertEqual(one({"op": "move_component", "designator": "R1", "rotation": 90}),
                         "MOVE|R1|0|||1|-1")
        self.assertEqual(one({"op": "move_component", "designator": "U1", "part": 2, "x": 10, "y": 20,
                              "mirror": True}), "MOVE|U1|2|100000|200000|-1|1")

    def test_move_text_from_a_check_schematic_suggestion(self):
        self.assertEqual(one({"op": "move_text", "designator": "C49", "name": "Designator", "x": 73.99,
                              "y": 180, "justification": 5, "orientation": 0}, "mm"),
                         "TEXT|C49|0|Designator|29129921|70866142|5|0|-1")

    def test_parameter_and_labels(self):
        self.assertEqual(one({"op": "set_parameter", "designator": "R1", "name": "Value", "value": "4k7",
                              "visible": True}), "PARAM|R1|0|Value|4k7|1")
        self.assertEqual(one({"op": "add_net_label", "x": 1, "y": 2, "text": "SDA", "justification": 2}),
                         "LABEL|10000|20000|0|2|SDA")
        self.assertEqual(one({"op": "add_power_port", "x": 0, "y": 0, "text": "GND", "style": "signal_ground",
                              "orientation": 3, "show_net_name": False}), "POWER|0|0|3|5|0|GND")

    def test_wire_and_delete(self):
        self.assertEqual(one({"op": "add_wire", "points": [[0, 0], [10, 0], [10, 5]]}),
                         "WIRE|0|0|100000|0|100000|50000")
        self.assertEqual(one({"op": "delete_at", "kind": "net_label", "x": 1, "y": 1, "text": "X"}),
                         "DELETE_AT|net_label|10000|10000|X")

    def test_place_component(self):
        self.assertEqual(one({"op": "place_component", "library": "C:\\lib\\R.SchLib", "symbol": "RES",
                              "designator": "R9", "x": 1, "y": 2, "rotation": 270}),
                         "PLACE|R9|C:\\lib\\R.SchLib|RES|10000|20000|3|0|")

    def test_errors_name_the_operation(self):
        cases = [
            ({"op": "spin"}, "must be one of"),
            ({"op": "delete_component"}, "needs designator"),
            ({"op": "add_junction", "x": 1, "y": 2, "size": 3}, "does not take size"),
            ({"op": "move_component", "designator": "R1", "x": 1}, "both x and y"),
            ({"op": "move_component", "designator": "R1", "rotation": 45}, "rotation"),
            ({"op": "move_text", "designator": "R1", "name": "Value", "justification": 9}, "0..8"),
            ({"op": "set_parameter", "designator": "R1", "name": "Value", "value": "a|b"}, "'|'"),
            ({"op": "add_wire", "points": [[0, 0]]}, "at least two"),
            ({"op": "delete_at", "kind": "pin", "x": 0, "y": 0}, "kind is one of"),
            ({"op": "place_component", "library": "x.IntLib", "symbol": "R", "designator": "R1",
              "x": 0, "y": 0}, ".SchLib"),
        ]
        for op, expected in cases:
            lines, err = encode_operations([{"op": "add_junction", "x": 0, "y": 0}, op])
            self.assertEqual(lines, [], op)
            self.assertIn("operation 2", err)
            self.assertIn(expected, err, op)
        self.assertEqual(encode_operations([], "mil"), ([], "operations is empty"))
        self.assertIn("unit", encode_operations([{"op": "add_junction", "x": 0, "y": 0}], "inch")[1])


PINS = [
    {"designator": "U20", "pin": "1", "name": "VCC", "x": 1000000, "y": 2000000},
    {"designator": "U20", "pin": "2", "name": "GND", "x": 1000000, "y": 1900000},
    {"designator": "U20", "pin": "3", "name": "GND", "x": 1000000, "y": 1800000},
]


class PinRefTest(unittest.TestCase):
    def test_designators_named(self):
        ops = [{"op": "add_wire", "points": ["u20.VCC", [0, 0]]}, {"op": "add_junction", "at": "R1.2"},
               {"op": "add_net_label", "x": 1, "y": 2, "text": "A.B"}]
        self.assertEqual(pin_designators(ops), ["R1", "U20"])

    def test_found_by_number_then_name(self):
        self.assertEqual(find_pin("U20.1", PINS)["name"], "VCC")
        self.assertEqual(find_pin("u20.vcc", PINS)["pin"], "1")
        with self.assertRaisesRegex(OpError, "give the pin number"):
            find_pin("U20.GND", PINS)
        with self.assertRaisesRegex(OpError, "no pin"):
            find_pin("U20.FOO", PINS)
        with self.assertRaisesRegex(OpError, "no component"):
            find_pin("U9.1", PINS)

    def test_resolved_into_points(self):
        ops, err = resolve_pins([{"op": "add_wire", "points": ["U20.VCC", [50, 200]]},
                                 {"op": "add_net_label", "at": "U20.3", "text": "N"}], PINS, "mil")
        self.assertEqual(err, "")
        self.assertEqual(ops[0]["points"], [[100.0, 200.0], [50, 200]])
        self.assertEqual((ops[1]["x"], ops[1]["y"]), (100.0, 180.0))
        self.assertNotIn("at", ops[1])
        self.assertIn("not both", resolve_pins([{"op": "add_junction", "at": "U20.1", "x": 1, "y": 1}], PINS)[1])

    def test_port(self):
        lines, err = encode_operations([{"op": "add_port", "x": 10, "y": 20, "name": "LATCH_EN",
                                         "io_type": "input", "style": "right", "width": 600}])
        self.assertEqual((lines, err), (["PORT|100000|200000|2|2|6000000|LATCH_EN"], ""))
        self.assertIn("io_type", encode_operations([{"op": "add_port", "x": 0, "y": 0, "name": "P",
                                                     "io_type": "sideways"}])[1])

    def test_port_styles_follow_altium(self):
        # TPortArrowStyle: none, left, right, left_right, none_vertical, top, bottom, top_bottom
        for name, n in (("none", 0), ("left_right", 3), ("none_vertical", 4), ("top", 5),
                        ("bottom", 6), ("top_bottom", 7)):
            lines, err = encode_operations([{"op": "add_port", "x": 0, "y": 0, "name": "P", "style": name}])
            self.assertEqual(lines[0].split("|")[4], str(n), name)
        self.assertIn("style", encode_operations([{"op": "add_port", "x": 0, "y": 0, "name": "P",
                                                   "style": 8}])[1])

    def test_part_changed_earlier_is_refused(self):
        moved = [{"op": "move_component", "designator": "U20", "x": 0, "y": 0},
                 {"op": "add_junction", "at": "U20.1"}]
        self.assertIn("earlier operation", resolve_pins(moved, PINS)[1])
        placed = [{"op": "place_component", "designator": "u20", "library": "C:/a.SchLib", "symbol": "S",
                   "x": 0, "y": 0}, {"op": "add_wire", "points": ["U20.1", [0, 0]]}]
        self.assertIn("operation 2", resolve_pins(placed, PINS)[1])
        # A reference before the move still sees the pin where it was read
        before = [{"op": "add_junction", "at": "U20.1"},
                  {"op": "move_component", "designator": "U20", "x": 0, "y": 0}]
        self.assertEqual(resolve_pins(before, PINS)[1], "")


MULTI = [
    # Pin 7 (VCC) is common to every part: listed with each placed part
    {"designator": "U1", "part": 1, "pin": "1", "name": "OUT", "x": 100000, "y": 0},
    {"designator": "U1", "part": 1, "pin": "7", "name": "VCC", "x": 200000, "y": 0},
    {"designator": "U1", "part": 2, "pin": "4", "name": "OUT", "x": 300000, "y": 0},
    {"designator": "U1", "part": 2, "pin": "7", "name": "VCC", "x": 400000, "y": 0},
]


class MultiPartTest(unittest.TestCase):
    def test_part_letter(self):
        self.assertEqual(find_pin("U1B.7", MULTI)["x"], 400000)
        self.assertEqual(find_pin("u1a.VCC", MULTI)["x"], 200000)
        self.assertEqual(find_pin("U1.4", MULTI)["part"], 2)
        with self.assertRaisesRegex(OpError, "part C of U1 is not on the sheet"):
            find_pin("U1C.1", MULTI)

    def test_common_pin_needs_the_part(self):
        with self.assertRaisesRegex(OpError, r"common to every part.*U1A, U1B.*U1A\.7"):
            find_pin("U1.7", MULTI)
        with self.assertRaisesRegex(OpError, "common to every part"):
            find_pin("U1.VCC", MULTI)
        with self.assertRaisesRegex(OpError, r"give the pin number and the part \(U1A, U1B\)"):
            find_pin("U1.OUT", MULTI)

    def test_letter_designators_asked_with_base(self):
        self.assertEqual(pin_designators([{"op": "add_junction", "at": "U1A.3"}]), ["U1", "U1A"])

    def test_part_named_with_letter(self):
        # Should Altium report U1A rather than U1, "U1.1" still finds it
        pins = [dict(p, designator="U1A") for p in MULTI[:2]]
        self.assertEqual(find_pin("U1.1", pins)["x"], 100000)
        self.assertEqual(find_pin("U1A.1", pins)["x"], 100000)


class SheetAndWireTest(unittest.TestCase):
    def test_sheet_symbol(self):
        lines, error = encode_operations([{"op": "edit_sheet_symbol", "sheet": "Filter", "width": 800, "height": 300,
                                           "fill_color": "#FFFFB0", "line_width": "small", "file_x": 10, "file_y": 20}])
        self.assertEqual(error, "")
        self.assertEqual(lines, ["SHEETSYM|Filter|||8000000|3000000|11599871||1|||100000|200000"])
        self.assertIn("together", encode_operations([{"op": "edit_sheet_symbol", "sheet": "F", "name_x": 1}])[1])
        self.assertIn("#RRGGBB", encode_operations([{"op": "edit_sheet_symbol", "sheet": "F", "fill_color": "red"}])[1])
        self.assertIn("positive", encode_operations([{"op": "edit_sheet_symbol", "sheet": "F", "width": 0}])[1])

    def test_sheet_entry(self):
        lines, error = encode_operations([{"op": "edit_sheet_entry", "sheet": "F", "name": "IN", "side": "right",
                                           "distance": 2.54, "io_type": "input"}], "mm")
        self.assertEqual(lines, ["SHEETENTRY|F|IN|1|1000000|2||"])
        self.assertIn("side", encode_operations([{"op": "edit_sheet_entry", "sheet": "F", "name": "IN",
                                                  "side": "up"}])[1])
        # The distance runs from the left edge on the top and bottom sides
        error = encode_operations([{"op": "edit_sheet_entry", "sheet": "F", "name": "IN", "side": "top",
                                    "distance": -1}])[1]
        self.assertIn("left edge on the top and bottom", error)

    def test_sheet_entry_styles_follow_altium(self):
        # The same TPortArrowStyle order as ports: top_bottom is 7, none_vertical 4
        for name, n in (("left_right", 3), ("none_vertical", 4), ("top", 5), ("bottom", 6), ("top_bottom", 7)):
            lines, _ = encode_operations([{"op": "edit_sheet_entry", "sheet": "F", "name": "IN", "style": name}])
            self.assertEqual(lines[0].split("|")[6], str(n), name)

    def test_wire_vertex_and_label(self):
        lines, _ = encode_operations([{"op": "move_wire_vertex", "x": 1, "y": 2, "to_x": 3, "to_y": 4},
                                      {"op": "move_net_label", "x": 1, "y": 2, "text": "A", "snap_to_wire_end": True},
                                      {"op": "move_net_label", "x": 1, "y": 2, "to_x": 5, "to_y": 6,
                                       "orientation": 1}])
        self.assertEqual(lines, ["WIREVTX|10000|20000|30000|40000", "LABELMOVE|10000|20000|A|||||1000000",
                                 "LABELMOVE|10000|20000||50000|60000|1||"])
        self.assertIn("together", encode_operations([{"op": "move_net_label", "x": 1, "y": 2, "to_x": 5}])[1])


class ReplaceComponentTest(unittest.TestCase):
    def test_encoding(self):
        self.assertEqual(one({"op": "replace_component", "designator": "D1", "item": "CMP-0001-1"}),
                         "REPLACE|D1|0||CMP-0001-1||0|")
        self.assertEqual(one({"op": "replace_component", "designator": "D2", "item": "CMP-0001-1",
                              "workspace": "Acme", "keep_pin": 2, "dry_run": True}),
                         "REPLACE|D2|0|Acme|CMP-0001-1|2|1|")
        self.assertIn("item is", encode_operations([{"op": "replace_component", "designator": "D1",
                                                     "item": " "}])[1])
        self.assertIn("needs item", encode_operations([{"op": "replace_component", "designator": "D1"}])[1])
        # From a symbol library file: item is the symbol's name
        self.assertEqual(one({"op": "replace_component", "designator": "D1", "item": "DIODE",
                              "library": "C:\\Lib\\Parts.SchLib"}),
                         "REPLACE|D1|0||DIODE||0|C:\\Lib\\Parts.SchLib")
        self.assertIn("not both", encode_operations([{"op": "replace_component", "designator": "D1", "item": "X",
                                                      "library": "C:\\Lib\\Parts.SchLib", "workspace": "Acme"}])[1])
        self.assertIn(".SchLib", encode_operations([{"op": "replace_component", "designator": "D1", "item": "X",
                                                     "library": "C:\\Lib\\Parts.IntLib"}])[1])

    def test_a_later_reference_to_the_replaced_part_is_refused(self):
        ops = [{"op": "replace_component", "designator": "U20", "item": "CMP-0001-1"},
               {"op": "add_junction", "at": "U20.1"}]
        self.assertIn("earlier operation", resolve_pins(ops, PINS)[1])

    # A two-pin part, 400 mil between the pins, replaced by one with 500 mil:
    # pin 1 kept at x=700, the wire at pin 2 follows
    DETAIL = {
        "op": "replace_component", "designator": "D1", "dry_run": False, "positions_final": True,
        "pins": [
            {"pin": "1", "name": "A", "new_name": "A", "old_x": 7000000, "old_y": 1000000,
             "new_x": 7000000, "new_y": 1000000, "old_direction": 2, "new_direction": 2},
            {"pin": "2", "name": "K", "new_name": "K", "old_x": 11000000, "old_y": 1000000,
             "new_x": 12000000, "new_y": 1000000, "old_direction": 0, "new_direction": 0}],
        "wires_moved": [{"pin": "2", "from_x": 11000000, "from_y": 1000000, "to_x": 12000000, "to_y": 1000000}],
        "wires_not_moved": [],
        "shown_texts": [
            {"name": "Designator", "text": "D1", "left": 0, "bottom": 0, "right": 100, "top": 100},
            {"name": "Comment", "text": "X_PART", "left": 0, "bottom": 200, "right": 900, "top": 300},
            {"name": "Value", "text": "=Manufacturer_Part_Number", "left": 100, "bottom": 250, "right": 800,
             "top": 350}],
    }

    def test_footprint_models_listed(self):
        r = replace_report(dict(self.DETAIL, new_footprint="FP-LD", new_footprints="FP-LD,FP-MD"))
        self.assertEqual(r["new_footprints"], ["FP-LD", "FP-MD"])
        self.assertEqual(replace_report(dict(self.DETAIL, new_footprints=""))["new_footprints"], [])

    def test_report_in_mil(self):
        r = replace_report(self.DETAIL)
        self.assertEqual(r["pins"][1]["old"], [1100.0, 100.0])
        self.assertEqual(r["pins"][1]["new"], [1200.0, 100.0])
        self.assertFalse(r["pins"][1]["direction_changed"])
        self.assertEqual(r["pin_spacing"], [{"pins": ["1", "2"], "old": 400.0, "new": 500.0}])
        self.assertTrue(r["spacing_changed"])
        self.assertEqual(r["wires_moved"], [{"pin": "2", "from": [1100.0, 100.0], "to": [1200.0, 100.0]}])
        self.assertNotIn("warnings", r)

    def test_overlapping_texts(self):
        r = replace_report(self.DETAIL)
        self.assertEqual(r["overlapping_texts"], [["Comment", "Value"]])
        self.assertEqual(r["shown_texts"][1], {"name": "Comment", "text": "X_PART", "box": [0.0, 0.02, 0.09, 0.03]})
        # A dry run shows the texts posed as a real run would, unless the part is mirrored
        self.assertEqual(replace_report(dict(self.DETAIL, dry_run=True))["overlapping_texts"], [["Comment", "Value"]])
        self.assertNotIn("overlapping_texts", replace_report(dict(self.DETAIL, dry_run=True, positions_final=False)))

    def test_unmoved_wire_is_a_warning(self):
        d = dict(self.DETAIL, wires_moved=[], wires_not_moved=[
            {"pin": "2", "from_x": 0, "from_y": 0, "to_x": 100000, "to_y": 0, "reason": "a wire has a corner at the pin"}])
        r = replace_report(d, "mm")
        self.assertEqual(r["wires_not_moved"][0]["to"], [0.254, 0.0])
        self.assertIn("pins 2 moved without their wires", r["warnings"][0])
        self.assertIn("would move", replace_report(dict(d, dry_run=True))["warnings"][0])
        # A mirrored part in a dry run: positions not final, so no warning
        self.assertNotIn("warnings", replace_report(dict(d, dry_run=True, positions_final=False)))

    def test_a_pin_on_its_old_wire_is_no_warning(self):
        wire = {"pin": "2", "from_x": 11000000, "from_y": 1000000, "to_x": 12000000, "to_y": 1000000}
        r = replace_report(dict(self.DETAIL, wires_moved=[], wires_removed=[wire]))
        self.assertEqual(r["wires_removed"], [{"pin": "2", "from": [1100.0, 100.0], "to": [1200.0, 100.0]}])
        self.assertEqual((r["wires_not_moved"], r["wires_kept"]), ([], []))
        self.assertNotIn("warnings", r)
        r = replace_report(dict(self.DETAIL, wires_moved=[], wires_kept=[dict(wire, reason="a net label is on it")]))
        self.assertEqual(r["wires_kept"], [{"pin": "2", "reason": "a net label is on it", "from": [1100.0, 100.0],
                                            "to": [1200.0, 100.0]}])
        self.assertNotIn("warnings", r)

    def test_unique_id_not_kept_is_a_warning_only(self):
        d = dict(self.DETAIL, unique_id={"old": "AAAAAAAA", "new": "BBBBBBBB", "kept": False},
                 mirrored_as_before=True, pins_pointing_another_way="")
        r = replace_report(d)
        self.assertEqual(r["unique_id"], {"old": "AAAAAAAA", "new": "BBBBBBBB", "kept": False})
        self.assertEqual(len(r["warnings"]), 1)
        self.assertIn("BBBBBBBB instead of AAAAAAAA", r["warnings"][0])
        kept = dict(d, unique_id={"old": "AAAAAAAA", "new": "AAAAAAAA", "kept": True})
        self.assertNotIn("warnings", replace_report(kept))

    def test_mirrored_dry_run_gives_spacing_only(self):
        r = replace_report(dict(self.DETAIL, dry_run=True, positions_final=False))
        self.assertIsNone(r["pins"][1]["new"])
        self.assertIsNone(r["pins"][1]["direction_changed"])
        # What became of the wires is not known either: null, not "none"
        for key in ("wires_moved", "wires_not_moved", "wires_removed", "wires_kept"):
            self.assertIsNone(r[key], key)
        self.assertEqual(r["pin_spacing"][0]["new"], 500.0)
        self.assertIn("only pin_spacing is exact", r["note"])

    def test_mirrored_part_checked_after_placing(self):
        r = replace_report(dict(self.DETAIL, mirrored_as_before=False, pins_pointing_another_way="1 2"))
        self.assertEqual(len(r["warnings"]), 2)
        self.assertIn("pins 1 2 point another way", r["warnings"][0])


class WireVertexReportTest(unittest.TestCase):
    def test_slanted_segment_is_reported(self):
        r = wire_vertex_report({"op": "move_wire_vertex", "x": 149000000, "y": 89000000,
                                "to_x": 145000000, "to_y": 89000000, "slanted": True})
        self.assertEqual(r["from"], [14900.0, 8900.0])
        self.assertEqual(r["to"], [14500.0, 8900.0])
        self.assertIn("slant", r["warning"])


if __name__ == "__main__":
    unittest.main()
