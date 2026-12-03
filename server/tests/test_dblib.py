"""Unit tests for dblib (pure Python, no Altium needed).

Run from server/:  python -m unittest tests.test_dblib -v
"""
import os
import sys
import tempfile
import unittest
import zipfile
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

import dblib  # noqa: E402
import sch_edit  # noqa: E402

DBLIB = """[OutputDatabaseLinkFile]
Version=1.1
[DatabaseLinks]
ConnectionString=Provider=Microsoft.ACE.OLEDB.12.0;Data Source=x.xlsx
LibraryDatabasePath=Lib.xlsx
DatabasePathRelative=1
[Table1]
TableName=Resistor$
Enabled=True
[Table2]
TableName=README$
Enabled=False
[FieldMap1]
Options=FieldName=Resistor$.PartNr|TableNameOnly=Resistor$|FieldNameOnly=PartNr|FieldType=0|ParameterName=PartNr|VisibleOnAdd=False
[FieldMap2]
Options=FieldName=Resistor$.Library Ref|TableNameOnly=Resistor$|FieldNameOnly=Library Ref|FieldType=1|ParameterName=[Library Ref]|VisibleOnAdd=False
[FieldMap3]
Options=FieldName=Resistor$.Library Path|TableNameOnly=Resistor$|FieldNameOnly=Library Path|FieldType=1|ParameterName=[Library Path]|VisibleOnAdd=False
[FieldMap4]
Options=FieldName=Resistor$.Footprint Ref|TableNameOnly=Resistor$|FieldNameOnly=Footprint Ref|FieldType=1|ParameterName=[Footprint Ref]|VisibleOnAdd=False
[FieldMap5]
Options=FieldName=Resistor$.Description|TableNameOnly=Resistor$|FieldNameOnly=Description|FieldType=1|ParameterName=[Description]|VisibleOnAdd=False
[FieldMap6]
Options=FieldName=Resistor$.Value|TableNameOnly=Resistor$|FieldNameOnly=Value|FieldType=1|ParameterName=Value|VisibleOnAdd=True
"""

M = 'xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"'
R = 'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"'
HEAD = ["PartNr", "Description", "Value", "Tolerance", "Library Ref", "Library Path", "Footprint Ref", "Mouser"]
ROW = ["R-1K", "Resistor 1k", "1k", None, "RES", "Resistor/R.SchLib", "R0603", ""]


def _xlsx(path, replace=None, sheet="Resistor"):
    row_values = [(replace or {}).get(v, v) for v in ROW]
    strings = HEAD + [v for v in row_values if v]
    cells = []
    for r, values in ((1, HEAD), (2, row_values)):
        row = []
        for i, v in enumerate(values):
            ref = f"{chr(65 + i)}{r}"
            if v is None:     # Tolerance: 0.005 shown as a percentage
                row.append(f'<c r="{ref}" s="1"><v>0.005</v></c>')
            elif v:
                row.append(f'<c r="{ref}" t="s"><v>{strings.index(v)}</v></c>')
        cells.append(f'<row r="{r}">{"".join(row)}</row>')
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("xl/workbook.xml", f'<workbook {M} {R}><sheets><sheet name="{sheet}" r:id="rId1"/>'
                                      f'</sheets></workbook>')
        z.writestr("xl/_rels/workbook.xml.rels",
                   '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                   '<Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>')
        z.writestr("xl/sharedStrings.xml", f'<sst {M}>' + "".join(f"<si><t>{s}</t></si>" for s in strings) + "</sst>")
        z.writestr("xl/styles.xml", f'<styleSheet {M}><cellXfs><xf numFmtId="0"/><xf numFmtId="10"/></cellXfs>'
                                    '</styleSheet>')
        z.writestr("xl/worksheets/sheet1.xml", f'<worksheet {M}><sheetData>{"".join(cells)}</sheetData></worksheet>')


class DbLibTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.lib = os.path.join(self.dir, "Lib.DbLib")
        with open(self.lib, "w") as f:
            f.write(DBLIB)
        _xlsx(os.path.join(self.dir, "Lib.xlsx"))
        os.makedirs(os.path.join(self.dir, "Resistor"))
        open(os.path.join(self.dir, "Resistor", "R.SchLib"), "w").close()

    def test_read_dblib(self):
        lib = dblib.read_dblib(self.lib)
        self.assertEqual(lib["tables"], ["Resistor$"])
        self.assertEqual(lib["database"], os.path.join(self.dir, "Lib.xlsx"))
        self.assertTrue(lib["fields"]["Resistor$"][0]["key"])

    def test_place_operation(self):
        with mock.patch.object(dblib, "decimal_separator", return_value=","):
            op = dblib.place_operation({"op": "place_component", "dblib": self.lib, "part_number": "R-1K",
                                        "designator": "R9", "x": 100, "y": 200})
        self.assertEqual((op["symbol"], op["db_table"], op["db_key"]), ("RES", "Resistor$", "R-1K"))
        self.assertEqual(op["library"], os.path.join(self.dir, "Resistor", "R.SchLib"))
        self.assertEqual(op["db_description"], "Resistor 1k")
        self.assertEqual(op["db_footprints"], ["R0603"])
        self.assertEqual(op["comment"], "")      # no Comment column: the symbol keeps its own
        params = {n: (v, vis) for n, v, vis in op["db_parameters"]}
        self.assertEqual(params["Value"], ("1k", True))
        self.assertEqual(params["Tolerance"], ("0,5%", False))   # percent format, decimal comma
        self.assertEqual(params["Mouser"], ("", False))
        self.assertNotIn("Library Ref", params)                  # Altium's own fields are not parameters
        self.assertNotIn("dblib", op)
        lines, error = sch_edit.encode_operations([op])
        self.assertEqual(error, "")
        f = lines[0].split("|")
        self.assertEqual(f[9:15], ["DB", "Lib.DbLib", "Resistor$", "R-1K", "Resistor 1k", str(len(params))])
        self.assertEqual(f[-2:], ["1", "R0603"])

    def test_errors(self):
        with self.assertRaisesRegex(dblib.DbLibError, "not a key"):
            dblib.place_operation({"dblib": self.lib, "part_number": "R-2K"})
        with self.assertRaisesRegex(dblib.DbLibError, "no enabled table"):
            dblib.place_operation({"dblib": self.lib, "part_number": "R-1K", "table": "Capacitor"})
        with self.assertRaisesRegex(dblib.DbLibError, "not found"):
            dblib.read_dblib(os.path.join(self.dir, "none.DbLib"))

    def _write_lib(self, text):
        with open(self.lib, "w") as f:
            f.write(text)

    def _params(self):
        op = dblib.place_operation({"dblib": self.lib, "part_number": "R-1K", "designator": "R9", "x": 0, "y": 0})
        return {n: (v, vis) for n, v, vis in op["db_parameters"]}

    def test_add_mode(self):
        # Value: do not add; Mouser (unmapped, blank): the library's "add only if not blank"
        self._write_lib(DBLIB.replace("ParameterName=Value|VisibleOnAdd=True",
                                      "ParameterName=Value|VisibleOnAdd=True|AddMode=1")
                        .replace("DatabasePathRelative=1", "DatabasePathRelative=1\nAddMode=3"))
        params = self._params()
        self.assertNotIn("Value", params)
        self.assertNotIn("Mouser", params)
        self.assertIn("Tolerance", params)
        self.assertIn("PartNr", params)

    def test_add_mode_field_overrides_default(self):
        self._write_lib(DBLIB.replace("FieldType=0|ParameterName=PartNr|VisibleOnAdd=False",
                                      "FieldType=0|ParameterName=PartNr|VisibleOnAdd=False|AddMode=2")
                        .replace("DatabasePathRelative=1", "DatabasePathRelative=1\nAddMode=1"))
        self.assertEqual(list(self._params()), ["PartNr"])

    def test_cell_with_a_pipe_is_named(self):
        _xlsx(os.path.join(self.dir, "Lib.xlsx"), {"Resistor 1k": "Resistor | 1k"})
        with self.assertRaisesRegex(dblib.DbLibError, r"cell B2 \(column 'Description'\)"):
            self._params()

    def test_broken_files(self):
        self._write_lib("AddMode=1 before any section\n[DatabaseLinks]\n")
        with self.assertRaisesRegex(dblib.DbLibError, "cannot read"):
            dblib.read_dblib(self.lib)
        with zipfile.ZipFile(os.path.join(self.dir, "Bad.xlsx"), "w") as z:
            z.writestr("xl/workbook.xml", "<workbook")
        with self.assertRaisesRegex(dblib.DbLibError, "cannot read sheet"):
            dblib.read_xlsx_sheet(os.path.join(self.dir, "Bad.xlsx"), "Resistor")

    def test_shared_string_index_past_the_end(self):
        bad = os.path.join(self.dir, "Bad.xlsx")
        with zipfile.ZipFile(bad, "w") as z:
            z.writestr("xl/workbook.xml", f'<workbook {M} {R}><sheets><sheet name="Resistor" r:id="rId1"/>'
                                          f'</sheets></workbook>')
            z.writestr("xl/_rels/workbook.xml.rels",
                       '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                       '<Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>')
            z.writestr("xl/sharedStrings.xml", f'<sst {M}><si><t>PartNr</t></si></sst>')
            z.writestr("xl/worksheets/sheet1.xml", f'<worksheet {M}><sheetData><row r="1">'
                                                   f'<c r="A1" t="s"><v>7</v></c></row></sheetData></worksheet>')
        with self.assertRaisesRegex(dblib.DbLibError, "cannot read sheet 'Resistor'.*IndexError"):
            dblib.read_xlsx_sheet(bad, "Resistor")

    def test_sheet_names(self):
        self.assertEqual(dblib.sheet_name("Resistor$"), "Resistor")
        self.assertEqual(dblib.sheet_name("'My Sheet$'"), "My Sheet")
        self.assertEqual(dblib.sheet_name("'Bob''s Parts$'"), "Bob's Parts")
        _xlsx(os.path.join(self.dir, "Lib.xlsx"), sheet="My Resistors")
        self._write_lib(DBLIB.replace("Resistor$", "'My Resistors$'"))
        op = dblib.place_operation({"dblib": self.lib, "part_number": "R-1K", "table": "My Resistors",
                                    "designator": "R9", "x": 0, "y": 0})
        self.assertEqual(op["db_table"], "'My Resistors$'")
        self.assertEqual(op["db_footprints"], ["R0603"])

    def test_field_maps_match_the_table_however_it_is_quoted(self):
        # The [Table] name and the field maps' TableNameOnly spelled differently
        _xlsx(os.path.join(self.dir, "Lib.xlsx"), sheet="My Resistors")
        for table, maps in (("'My Resistors$'", "My Resistors$"), ("My Resistors$", "'My Resistors$'"),
                            ("'My Resistors$'", "My Resistors")):
            with self.subTest(table=table, maps=maps):
                self._write_lib(DBLIB.replace("TableName=Resistor$", f"TableName={table}")
                                .replace("Resistor$", maps))
                lib = dblib.read_dblib(self.lib)
                self.assertEqual([m["field"] for m in dblib.field_maps(lib, table)][:2], ["PartNr", "Library Ref"])
                self.assertEqual(self._params()["Value"], ("1k", True))   # VisibleOnAdd from the map

    def test_sub_directories_only_when_asked(self):
        os.makedirs(os.path.join(self.dir, "deep", "er"))
        open(os.path.join(self.dir, "deep", "er", "X.SchLib"), "w").close()
        lib = dblib.read_dblib(self.lib)
        self.assertIsNone(dblib._find_file(lib, "X.SchLib"))
        lib["search_subdirectories"] = True
        self.assertEqual(dblib._find_file(lib, "X.SchLib"), os.path.join(self.dir, "deep", "er", "X.SchLib"))
        with mock.patch.object(dblib, "SEARCH_MAX_DEPTH", 2):
            self.assertIsNone(dblib._find_file(lib, "X.SchLib"))
        with mock.patch.object(dblib, "SEARCH_MAX_DIRS", 2):
            self.assertIsNone(dblib._find_file(lib, "X.SchLib"))


ACCESS_DBLIB = """[OutputDatabaseLinkFile]
Version=1.1
[DatabaseLinks]
ConnectionString=Provider=Microsoft.ACE.OLEDB.12.0;Data Source=Parts.mdb;Persist Security Info=False
AddMode=3
LeftQuote=[
RightQuote=]
LibraryDatabaseType=Microsoft Access
LibraryDatabasePath=Parts.mdb
DatabasePathRelative=1
LibrarySearchPath=Symbols
SearchSubDirectories=1
[Table1]
TableName=Parts Query
Enabled=True
UserWhere=0
UserWhereText=[PartNr] = '{PartNr}'
[Table2]
TableName=Old
Enabled=False
[Table3]
TableName=Plain
Enabled=True
UserWhereText=
[FieldMap1]
Options=FieldName=Parts Query.Symbol|TableNameOnly=Parts Query|FieldNameOnly=Symbol|FieldType=1|ParameterName=[Library Ref]|VisibleOnAdd=False|AddMode=0
[FieldMap2]
Options=FieldName=Parts Query.Footprint|TableNameOnly=Parts Query|FieldNameOnly=Footprint|FieldType=1|ParameterName=[Footprint Ref]|VisibleOnAdd=False|AddMode=0
[FieldMap3]
Options=FieldName=Parts Query.Other Symbol|TableNameOnly=Parts Query|FieldNameOnly=Other Symbol|FieldType=1|ParameterName=|VisibleOnAdd=False|AddMode=0
"""


class DatabaseTest(unittest.TestCase):
    """A DbLib on a database that is not an Excel file: the row comes from
    run_selects, replaced here (the real one needs Windows and a provider)."""
    def setUp(self):
        from tests.test_schematic_check import compound_file
        self.dir = tempfile.mkdtemp()
        self.lib = os.path.join(self.dir, "Lib.DbLib")
        with open(self.lib, "w") as f:
            f.write(ACCESS_DBLIB)
        os.makedirs(os.path.join(self.dir, "Symbols", "Deep"))
        header = b"|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|CompCount=2" \
                 b"|LibRef0=CAP|CompDescr0=|PartCount0=2|LibRef1=RES-2|CompDescr1=|PartCount1=2"
        self.schlib = os.path.join(self.dir, "Symbols", "Deep", "Passives.SchLib")
        with open(self.schlib, "wb") as f:
            f.write(compound_file(header.ljust(5000, b"\0"), b"x"))
        with open(os.path.join(self.dir, "Symbols", "Broken.SchLib"), "wb") as f:
            f.write(b"not a compound file")
        self.row = dblib.Row({"PartNr": "P-1", "Symbol": "res-2", "Footprint": "R0603", "Other Symbol": "X",
                              "Value": "1k", "Tolerance": "", "Gain": "0,5"})
        self.asked = []

    def _selects(self, lib, selects, value=None):
        self.asked.append((selects, value))
        if value is None:
            return [[dblib.Row({"First": "", "Second": ""})] for _ in selects]
        return [[self.row] if "Parts Query" in s else [] for s in selects]

    def _place(self, **extra):
        with mock.patch.object(dblib, "run_selects", self._selects):
            return dblib.place_operation(dict({"op": "place_component", "dblib": self.lib, "part_number": " P-1 "},
                                              **extra))

    def test_read_dblib(self):
        lib = dblib.read_dblib(self.lib)
        self.assertFalse(dblib.is_excel(lib))
        self.assertEqual(lib["tables"], ["Parts Query", "Plain"])
        self.assertEqual(lib["table_keys"], {"Parts Query": "PartNr"})
        self.assertEqual(lib["database"], os.path.join(self.dir, "Parts.mdb"))

    def test_connection_string(self):
        lib = dblib.read_dblib(self.lib)
        self.assertEqual(dblib._connection_string(lib),
                         f"Provider=Microsoft.ACE.OLEDB.12.0;Data Source={os.path.join(self.dir, 'Parts.mdb')};"
                         f"Persist Security Info=False;Mode=Read")
        other = dict(lib, connection="Provider=SQLOLEDB;Data Source=server;Initial Catalog=Parts;", database="")
        self.assertEqual(dblib._connection_string(other), "Provider=SQLOLEDB;Data Source=server;Initial Catalog=Parts")
        self.assertEqual(dblib._connection_string(dict(lib, connection="")),
                         f"Provider=Microsoft.ACE.OLEDB.12.0;Data Source={lib['database']};Mode=Read")

    def test_place_operation(self):
        op = self._place()
        self.assertEqual((op["symbol"], op["db_table"], op["db_key"]), ("res-2", "Parts Query", "P-1"))
        self.assertEqual(op["library"], self.schlib)             # found by the symbol's name, below the search path
        self.assertEqual(op["db_footprints"], ["R0603"])
        self.assertEqual(op["comment"], "")
        params = {n: v for n, v, _ in op["db_parameters"]}
        # The library's AddMode 3: a blank column is left out; a column mapped to no parameter too
        self.assertEqual(params, {"PartNr": "P-1", "Value": "1k", "Gain": "0,5"})
        # One call for the first column of the table without a key, one for the rows
        (first, no_value), (selects, value) = self.asked
        self.assertEqual((first, no_value), (["SELECT * FROM [Plain]"], None))
        self.assertEqual(selects, ["SELECT * FROM [Parts Query] WHERE [PartNr] = ?",
                                   "SELECT * FROM [Plain] WHERE [First] = ?"])
        self.assertEqual(value, "P-1")

    def test_table_given(self):
        self._place(table="parts query")
        self.assertEqual(self.asked, [(["SELECT * FROM [Parts Query] WHERE [PartNr] = ?"], "P-1")])
        with self.assertRaisesRegex(dblib.DbLibError, "no enabled table 'Old'"):
            self._place(table="Old")

    def test_not_found_and_errors(self):
        self.row = dblib.Row({"PartNr": "P-1", "Symbol": "NONE"})
        with self.assertRaisesRegex(dblib.DbLibError, "no .SchLib next to Lib.DbLib or on its search path holds"):
            self._place()
        with mock.patch.object(dblib, "run_selects", lambda lib, s, value=None: [[] for _ in s]):
            with self.assertRaisesRegex(dblib.DbLibError, "'P-9' is not a key in Lib.DbLib"):
                dblib.place_operation({"dblib": self.lib, "part_number": "P-9", "table": "Parts Query"})
        failed = lambda lib, s, value=None: [dblib.DbLibError("no such table") for _ in s]  # noqa: E731
        with mock.patch.object(dblib, "run_selects", failed):
            with self.assertRaisesRegex(dblib.DbLibError, "cannot look up 'P-1' in Lib.DbLib: Parts Query: no such"):
                dblib.place_operation({"dblib": self.lib, "part_number": "P-1", "table": "Parts Query"})

    def test_names_are_quoted_or_refused(self):
        lib = dblib.read_dblib(self.lib)
        self.assertEqual(dblib._quoted(lib, "My Table"), "[My Table]")
        for bad in ("a]b", "a;b", "a\nb"):
            with self.assertRaisesRegex(dblib.DbLibError, "cannot be used in a query"):
                dblib._quoted(lib, bad)

    def test_schlib_symbols(self):
        self.assertEqual(dblib.schlib_symbols(self.schlib), frozenset({"cap", "res-2"}))
        self.assertEqual(dblib.schlib_symbols(os.path.join(self.dir, "Symbols", "Broken.SchLib")), frozenset())
        self.assertEqual(dblib.schlib_symbols(os.path.join(self.dir, "none.SchLib")), frozenset())
        lib = dblib.read_dblib(self.lib)
        self.assertEqual(dblib.find_symbol_library(lib, "CAP"), self.schlib)
        self.assertIsNone(dblib.find_symbol_library(lib, "RES"))          # a whole name, not a part of one
        self.assertIsNone(dblib.find_symbol_library(dict(lib, search_subdirectories=False), "CAP"))

    @unittest.skipUnless(os.name == "nt", "the reader starts Windows PowerShell")
    def test_run_selects_reads_the_answer(self):
        import base64
        import subprocess
        b = lambda t: base64.b64encode(t.encode("utf-8")).decode()  # noqa: E731
        out = "\n".join(["TABLE", "ROW", f"{b('PartNr')} s {b('P-1')}", f"{b('Gain')} n {b('0.5')}",
                         f"{b('Note')} s ", b('Unit') + " s " + b("kΩ"),
                         "TABLE", "ERROR " + b("no such table"), "TABLE"])
        done = subprocess.CompletedProcess([], 0, stdout=out, stderr="")
        lib = dblib.read_dblib(self.lib)
        with mock.patch("subprocess.run", return_value=done) as run, \
                mock.patch.object(dblib, "decimal_separator", return_value=","):
            first, second, third = dblib.run_selects(lib, ["a", "b", "c"], "P-1")
        self.assertEqual(first, [{"PartNr": "P-1", "Gain": "0,5", "Note": "", "Unit": "kΩ"}])
        self.assertIsInstance(second, dblib.DbLibError)
        self.assertEqual(third, [])
        env = run.call_args.kwargs["env"]
        self.assertEqual((env["AMCP_DB_SQL"], env["AMCP_DB_VALUE"], env["AMCP_DB_HAS_VALUE"]), ("a\nb\nc", "P-1", "1"))
        self.assertTrue(env["AMCP_DB_CONN"].endswith(";Mode=Read"))
        failed = subprocess.CompletedProcess([], 0, stdout="FAILED " + b("provider is not registered"), stderr="")
        with mock.patch("subprocess.run", return_value=failed):
            with self.assertRaisesRegex(dblib.DbLibError, "cannot open the database of Lib.DbLib.*not installed"):
                dblib.run_selects(lib, ["a"], "P-1")


if __name__ == "__main__":
    unittest.main()
