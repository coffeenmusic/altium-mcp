"""The MODEL3D record of create_footprints_batch (no Altium needed).

The script runs only inside Altium, so these tests pin down the source: an
empty number raises, and Altium gives a model for a file that is not one.

Run from server/:  python -m unittest tests.test_footprint_models -v
"""
import re
import unittest
from pathlib import Path

PCB_UTILS = Path(__file__).resolve().parent.parent / "AltiumScript" / "pcb_utils.pas"


class Model3DSourceTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        text = PCB_UTILS.read_text(encoding="latin-1")
        cls.number = re.search(r"^function SpecNumber\b.*?^end;", text, re.M | re.S).group(0)
        batch = re.search(r"^function CreateFootprintsBatch\b.*?^end;", text, re.M | re.S).group(0)
        cls.model = batch[batch.index("ModelPath := "):batch.index("(Kind = 'PAD') then\n                begin")]

    def test_a_number_left_out_is_zero(self):
        # x|y are optional; '' in StrToFloat lost the whole model
        self.assertIn("Result := 0;", self.number)
        self.assertIn("if (S <> '') then", self.number)
        self.assertNotIn("SafeStrToFloat", self.model)
        for field in range(3, 9):
            self.assertIn(f"SpecNumber(Line, {field})", self.model)

    def test_a_file_without_a_shape_is_not_added(self):
        # Turned or raised, an empty file is a small block with an area
        check = self.model.index("if (Body.Area = 0) then")
        self.assertLess(self.model.index("Body.SetState_FromModel"), check)
        self.assertLess(check, self.model.index("Model.SetState("))
        self.assertLess(check, self.model.index("Board.AddPCBObject(Body)"))
        self.assertLess(check, self.model.index("LibComp.AddPCBObject(Body)"))
        self.assertLess(check, self.model.index("ModelCount := ModelCount + 1"))


if __name__ == "__main__":
    unittest.main()
