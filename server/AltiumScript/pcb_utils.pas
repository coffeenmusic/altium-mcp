const
    // Mechanical 1 to 1024: Altium numbers mechanical layers past 32
    MAX_MECH_LAYERS = 1024;

// Nil-safe access to the current PCB board. When no PCB document has ever
// been opened this session, PCBServer itself is nil and calling
// GetCurrentPCBBoard on it throws an access violation that leaves the
// script paused in the debugger - silently blocking every later script run.
// All board lookups must go through this helper.
function GetBoardSafe(Dummy: Integer): IPCB_Board;
begin
    Result := nil;
    if (PCBServer <> nil) then
        Result := PCBServer.GetCurrentPCBBoard;
end;

// Nil-safe access to the current PCB library (same hazard as GetBoardSafe)
function GetPcbLibSafe(Dummy: Integer): IPCB_Library;
begin
    Result := nil;
    if (PCBServer <> nil) then
        Result := PCBServer.GetCurrentPCBLibrary;
end;

// The tool never reads a library footprint's I_ObjectAddress: Altium Designer
// 26.12 raises an access violation on it that a script cannot catch. So a
// footprint is recognised by name, and no registration message is sent for
// a footprint or for a primitive added to one (the object is in the library
// either way; the view is refreshed at the end).

// Whether two library footprints are the same one. Names are unique in a
// library, and comparing them needs no object address.
function SameFootprint(A: IPCB_LibComponent; B: IPCB_LibComponent): Boolean;
begin
    Result := False;
    if (A = nil) or (B = nil) then Exit;
    Result := (UpperCase(A.Name) = UpperCase(B.Name));
end;

// A footprint text's justification (which point of the text sits at its
// x|y, as the Properties panel shows it) as the name the symbol records use
// (bottom_left ... center ... top_right); '' for a text that has none (its
// x|y is then the bottom-left corner, Altium's default)
function PcbTextJustificationName(Text: IPCB_Text): String;
var
    V : Integer;
begin
    Result := '';
    if not Text.AdvanceSnapping then Exit;
    V := Text.TTFInvertedTextJustify;
    // TAutoPositionJustify runs down each column (top-left 1, center-left
    // 2, bottom-left 3, top-center 4 ... bottom-right 9); the names run
    // along each row from the bottom
    if (V >= 1) and (V <= 9) then
        Result := JustificationName((2 - ((V - 1) mod 3)) * 3 + ((V - 1) div 3));
end;

// Give a footprint text a justification by name; False for an unknown name
function SetPcbTextJustification(Text: IPCB_Text; Name: String): Boolean;
var
    J : Integer;
begin
    J := JustificationValue(Name);
    Result := (J >= 0);
    if not Result then Exit;
    Text.AdvanceSnapping := True;
    Text.TTFInvertedTextJustify := (J mod 3) * 3 + (3 - (J div 3));
end;

// Put the justified point of every justified text of a footprint just
// created at the text's location (until now its bottom-left corner). Altium
// works out a text's extent, and with it the justified point (its snap
// point), only for the footprint shown in the editor, so the footprint is
// shown first.
procedure AnchorJustifiedTexts(PcbLib: IPCB_Library; LibComp: IPCB_LibComponent);
var
    Iter : IPCB_GroupIterator;
    Text : IPCB_Text;
    X, Y : Integer;
begin
    if (PcbLib = nil) or (LibComp = nil) then Exit;
    PcbLib.CurrentComponent := LibComp;
    Iter := LibComp.GroupIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(eTextObject));
    Text := Iter.FirstPCBObject;
    while (Text <> nil) do
    begin
        if Text.AdvanceSnapping then
        begin
            X := Text.XLocation;
            Y := Text.YLocation;
            Text.BeginModify;
            Text.SnapPointX := X;
            Text.SnapPointY := Y;
            Text.EndModify;
            Text.GraphicallyInvalidate;
        end;
        Text := Iter.NextPCBObject;
    end;
    LibComp.GroupIterator_Destroy(Iter);
end;

// The layer a footprint record names, eNoLayer for a name that is none.
// String2Layer knows Altium's fixed names ('Top Overlay', 'Mechanical Layer
// 1') but neither the name the editor shows for a mechanical layer
// ('Mechanical 1') nor one the library gave it ('Top Courtyard'), and
// answers eNoLayer for those without complaint. Named caches the library's
// own names (filled at the first name that needs them).
function FootprintLayer(PcbLib: IPCB_Library; LayerName: String; Named: TStringList): Integer;
var
    U     : String;
    N, i  : Integer;
    Mech  : IPCB_MechanicalLayer;
begin
    Result := String2Layer(Trim(LayerName));
    if (Result <> eNoLayer) then Exit;
    U := UpperCase(Trim(LayerName));
    if (U = '') then Exit;
    if (Copy(U, 1, 11) = 'MECHANICAL ') then
    begin
        N := StrToIntDef(Trim(Copy(U, 12, 8)), 0);
        if (N >= 1) and (N <= MAX_MECH_LAYERS) then
        begin
            Result := ILayer.MechanicalLayer(N);
            Exit;
        end;
    end;
    if (PcbLib = nil) then Exit;
    if (Named.Count = 0) then
    begin
        Named.Add('=');
        for i := 1 to MAX_MECH_LAYERS do
        begin
            Mech := PcbLib.Board.LayerStack_V7.LayerObject_V7[ILayer.MechanicalLayer(i)];
            if (Mech <> nil) then
                if (Named.IndexOfName(UpperCase(Mech.Name)) < 0) then
                    Named.Add(UpperCase(Mech.Name) + '=' + IntToStr(ILayer.MechanicalLayer(i)));
        end;
    end;
    if (Named.IndexOfName(U) >= 0) then
        Result := StrToIntDef(Named.Values[U], eNoLayer);
end;

// Create many footprints in a single script run from a spec file (plain
// text, pipe-delimited; coords in mils, layers as names, shapes/hole types
// as raw enum ints - symmetric with get_footprint_primitives):
//   FPLIB|<path to .PcbLib>              (optional first line - focus/open)
//   FOOTPRINT|<name>|<description>
//   EDITFOOTPRINT|<name>                 add MODEL3D records to an existing
//                                        footprint (never creates one)
//   PAD|name|x|y|rot|layer|plated|hole_size|hole_type|hole_width|hole_rot|top_x|top_y|top_shape[|corner_pct[|mode|mid_x|mid_y|mid_shape|bot_x|bot_y|bot_shape[|paste_mode|paste_exp|mask_mode|mask_exp]]]
//       (mask modes are TMaskExpansionMode ints: 0 no mask, 1 rule, 2 manual;
//        every pad created is locked)
//   MODEL3D|<STEP file>|<layer>|<rot_x>|<rot_y>|<rot_z>|<z_offset>[|<x>|<y>[|<embed 1/0>]]
//   TRACK|x1|y1|x2|y2|width|layer
//   ARC|cx|cy|radius|start_angle|end_angle|width|layer
//   FILL|x1|y1|x2|y2|rotation|layer
//   TEXT|x|y|size|width|rotation|layer|mirror|ttf|text[|justification]
function CreateFootprintsBatch(SpecFilePath: String): String;
var
    PcbLib      : IPCB_Library;
    LibComp     : IPCB_LibComponent;
    ServerDoc   : IServerDocument;
    Lines       : TStringList;
    FailedArray : TStringList;
    ResultProps : TStringList;
    Pad         : IPCB_Pad;
    Track       : IPCB_Track;
    Arc         : IPCB_Arc;
    Fill        : IPCB_Fill;
    Text        : IPCB_Text;
    Region      : IPCB_Region;
    Contour     : IPCB_Contour;
    Via         : IPCB_Via;
    Body        : IPCB_ComponentBody;
    Model       : IPCB_Model;
    Line, Kind  : String;
    LibPath     : String;
    FieldValue  : String;
    CurMode     : String;
    ModelPath   : String;
    CreatedCount: Integer;
    EditedCount : Integer;
    ModelCount  : Integer;
    PrimErrors  : Integer;
    OX, OY      : Integer;
    i, V        : Integer;
    NeedSnap    : Boolean;
    Matched     : Boolean;
    Shown       : Boolean;
    Problems    : TStringList;
    LayerNames  : TStringList;
    LayerId     : Integer;
    HighLayerId : Integer;
    LayerField  : Integer;


begin
    if not FileExists(SpecFilePath) then
    begin
        Result := 'ERROR: Spec file not found: ' + SpecFilePath;
        Exit;
    end;

    Lines := TStringList.Create;
    FailedArray := TStringList.Create;
    ResultProps := TStringList.Create;
    Problems := TStringList.Create;
    LayerNames := TStringList.Create;
    LibComp := nil;
    PcbLib := nil;
    CurMode := '';
    NeedSnap := False;
    Shown := False;
    OX := 0;
    OY := 0;
    CreatedCount := 0;
    EditedCount := 0;
    ModelCount := 0;
    PrimErrors := 0;

    try
        Lines.LoadFromFile(SpecFilePath);

        // One undo step for the whole batch; this is also what marks the
        // library as modified (the user saves it)
        PCBServer.PreProcess;

        for i := 0 to Lines.Count - 1 do
        begin
            ReportProgress;
            Line := Lines[i];
            Kind := UpperCase(Trim(GetFieldFromPipeString(Line, 0)));

            try
                // The record's layer. An object given a layer that is none
                // is dropped by Altium later, without a word (a 3D body
                // when another footprint is shown), so it is refused here.
                LayerField := 0;
                LayerId := eNoLayer;
                HighLayerId := eNoLayer;
                if (LibComp <> nil) and ((Kind = 'MODEL3D') or (CurMode <> 'EDITFOOTPRINT')) then
                begin
                    if (Kind = 'REGION') then LayerField := 1
                    else if (Kind = 'MODEL3D') then LayerField := 2
                    else if (Kind = 'PAD') or (Kind = 'VIA') then LayerField := 5
                    else if (Kind = 'TRACK') or (Kind = 'FILL') or (Kind = 'TEXT') then LayerField := 6
                    else if (Kind = 'ARC') then LayerField := 7;
                end;
                if (LayerField > 0) then
                begin
                    FieldValue := Trim(GetFieldFromPipeString(Line, LayerField));
                    LayerId := FootprintLayer(PcbLib, FieldValue, LayerNames);
                    if (LayerId <> eNoLayer) and (Kind = 'VIA') then
                    begin
                        FieldValue := Trim(GetFieldFromPipeString(Line, 6));
                        HighLayerId := FootprintLayer(PcbLib, FieldValue, LayerNames);
                        if (HighLayerId = eNoLayer) then LayerId := eNoLayer;
                    end;
                    if (LayerId = eNoLayer) then
                    begin
                        Problems.Add('"' + JSONEscapeString(LibComp.Name + ': line ' + IntToStr(i + 1) + ': ' + Kind +
                            ' left out - unknown layer "' + FieldValue + '"') + '"');
                        Kind := '';
                    end;
                end;

                if (Kind = 'FPLIB') then
                begin
                    // Stop unless that library is now the focused one -
                    // never work on whatever else is focused
                    LibPath := Trim(GetFieldFromPipeString(Line, 1));
                    if FileExists(LibPath) then
                        ServerDoc := OpenLibraryDocument('PcbLib', LibPath);
                    PcbLib := GetPcbLibSafe(0);
                    Matched := False;
                    if (PcbLib <> nil) then
                        Matched := (NormalizedPath(PcbLib.Board.FileName) = NormalizedPath(LibPath));
                    if not Matched then
                    begin
                        PCBServer.PostProcess;
                        Result := 'ERROR: Could not open and focus ' + LibPath + ' - nothing was created';
                        Exit;
                    end;
                end
                else if (Kind = 'FOOTPRINT') or (Kind = 'EDITFOOTPRINT') then
                begin
                    if NeedSnap then
                        AnchorJustifiedTexts(PcbLib, LibComp);
                    NeedSnap := False;
                    PcbLib := GetPcbLibSafe(0);
                    // Focus can drift between chunks - retry via the opened
                    // document before giving up
                    if (PcbLib = nil) and (ServerDoc <> nil) then
                    begin
                        Client.ShowDocument(ServerDoc);
                        Sleep(1000);
                        PcbLib := GetPcbLibSafe(0);
                    end;
                    if (PcbLib = nil) then
                    begin
                        PCBServer.PostProcess;
                        Result := 'ERROR: No PCB library document is active';
                        Exit;
                    end;
                    CurMode := Kind;
                    OX := 0;
                    OY := 0;
                    Shown := False;
                    if (Kind = 'EDITFOOTPRINT') then
                    begin
                        LibComp := FindLibFootprint(PcbLib, Trim(GetFieldFromPipeString(Line, 1)));
                        if (LibComp = nil) then
                        begin
                            FailedArray.Add('"' + JSONEscapeString(Trim(GetFieldFromPipeString(Line, 1))) + '"');
                            Problems.Add('"' + JSONEscapeString(Trim(GetFieldFromPipeString(Line, 1)) +
                                ': not in the library (EDITFOOTPRINT never creates a footprint)') + '"');
                        end
                        else
                        begin
                            EditedCount := EditedCount + 1;
                            // The library board holds the footprint shown in
                            // the editor, in library coordinates (offset by the
                            // library origin), and writes it back to the
                            // footprint when another one is shown
                            if (PcbLib.CurrentComponent <> nil) then
                                if SameFootprint(PcbLib.CurrentComponent, LibComp) then
                                begin
                                    Shown := True;
                                    OX := PcbLib.Board.XOrigin;
                                    OY := PcbLib.Board.YOrigin;
                                end;
                        end;
                    end
                    else
                    begin
                        LibComp := PCBServer.CreatePCBLibComp;
                        LibComp.Name := Trim(GetFieldFromPipeString(Line, 1));
                        LibComp.Description := GetFieldFromPipeString(Line, 2);
                        PcbLib.RegisterComponent(LibComp);
                        CreatedCount := CreatedCount + 1;
                    end;
                end
                else if (LibComp <> nil) and (Kind = 'MODEL3D') then
                begin
                    ModelPath := Trim(GetFieldFromPipeString(Line, 1));
                    if not FileExists(ModelPath) then
                        Problems.Add('"' + JSONEscapeString(LibComp.Name + ': 3D model file not found: ' + ModelPath) + '"')
                    else
                    begin
                        Body := PCBServer.PCBObjectFactory(eComponentBodyObject, eNoDimension, eCreate_Default);
                        Model := Body.ModelFactory_FromFilename(ModelPath, False);
                        if (Model = nil) then
                            Problems.Add('"' + JSONEscapeString(LibComp.Name + ': could not load 3D model ' + ModelPath) + '"')
                        else
                        begin
                            // Embedded unless the embed field is 0
                            if (Trim(GetFieldFromPipeString(Line, 9)) = '0') then
                                Model.Embed := False;
                            Model.SetState(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 3))),
                                           SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 4))),
                                           SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 5))),
                                           MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 6)))));
                            Body.Model := Model;
                            Body.SetState_FromModel;
                            Body.Layer := LayerId;
                            Body.MoveByXY(OX + MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 7)))),
                                          OY + MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 8)))));
                            // Added to the footprint itself, a body for the
                            // shown footprint is lost when another is shown
                            if Shown then
                            begin
                                PcbLib.Board.AddPCBObject(Body);
                                PCBServer.SendMessageToRobots(PcbLib.Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Body.I_ObjectAddress);
                            end
                            else
                            begin
                                LibComp.AddPCBObject(Body);
                            end;
                            ModelCount := ModelCount + 1;
                        end;
                    end;
                end
                else if (LibComp <> nil) and (CurMode = 'EDITFOOTPRINT') and (Kind <> '') then
                    Problems.Add('"' + JSONEscapeString('line ' + IntToStr(i + 1) + ': ' + Kind +
                        ' is ignored - only MODEL3D can be added to an existing footprint') + '"')
                else if (LibComp <> nil) and (Kind = 'PAD') then
                begin
                    Pad := PCBServer.PCBObjectFactory(ePadObject, eNoDimension, eCreate_Default);
                    // Pad name is NOT trimmed - round-trip fidelity preserves
                    // whitespace and even control characters found in source data
                    Pad.Name := GetFieldFromPipeString(Line, 1);
                    // Mode first so per-stack sizes land correctly
                    FieldValue := Trim(GetFieldFromPipeString(Line, 15));
                    if (FieldValue <> '') then
                        Pad.Mode := StrToInt(FieldValue)
                    else
                        Pad.Mode := ePadMode_Simple;
                    Pad.x := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 2))));
                    Pad.y := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 3))));
                    Pad.Layer := LayerId;
                    Pad.Plated := (Trim(GetFieldFromPipeString(Line, 6)) = '1');
                    Pad.HoleSize := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 7))));
                    Pad.HoleType := StrToInt(Trim(GetFieldFromPipeString(Line, 8)));
                    Pad.HoleWidth := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 9))));
                    Pad.HoleRotation := SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 10)));
                    Pad.TopXSize := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 11))));
                    Pad.TopYSize := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 12))));
                    Pad.TopShape := StrToInt(Trim(GetFieldFromPipeString(Line, 13)));
                    FieldValue := Trim(GetFieldFromPipeString(Line, 14));
                    if (FieldValue <> '') then
                        Pad.StackCRPctOnLayer[eTopLayer] := StrToInt(FieldValue);
                    if (Pad.Mode <> ePadMode_Simple) then
                    begin
                        Pad.MidXSize := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 16))));
                        Pad.MidYSize := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 17))));
                        Pad.MidShape := StrToInt(Trim(GetFieldFromPipeString(Line, 18)));
                        Pad.BotXSize := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 19))));
                        Pad.BotYSize := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 20))));
                        Pad.BotShape := StrToInt(Trim(GetFieldFromPipeString(Line, 21)));
                    end;
                    // Paste and solder mask expansion; omitted keeps the
                    // default (rule)
                    FieldValue := SetPadMaskExpansion(Pad, Trim(GetFieldFromPipeString(Line, 22)), Trim(GetFieldFromPipeString(Line, 23)),
                                                      Trim(GetFieldFromPipeString(Line, 24)), Trim(GetFieldFromPipeString(Line, 25)));
                    if (FieldValue <> '') then
                        Problems.Add('"' + JSONEscapeString(LibComp.Name + ' pad ' + Pad.Name + ': ' + FieldValue) + '"');
                    // Rotation last: it rotates the pad about its location
                    Pad.Rotation := SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 4)));
                    // Every pad the tool creates is locked
                    Pad.Moveable := False;
                    LibComp.AddPCBObject(Pad);
                end
                else if (LibComp <> nil) and (Kind = 'TRACK') then
                begin
                    Track := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
                    Track.x1 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 1))));
                    Track.y1 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 2))));
                    Track.x2 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 3))));
                    Track.y2 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 4))));
                    Track.Width := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 5))));
                    Track.Layer := LayerId;
                    LibComp.AddPCBObject(Track);
                end
                else if (LibComp <> nil) and (Kind = 'ARC') then
                begin
                    Arc := PCBServer.PCBObjectFactory(eArcObject, eNoDimension, eCreate_Default);
                    Arc.XCenter := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 1))));
                    Arc.YCenter := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 2))));
                    Arc.Radius := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 3))));
                    Arc.StartAngle := SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 4)));
                    Arc.EndAngle := SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 5)));
                    Arc.LineWidth := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 6))));
                    Arc.Layer := LayerId;
                    LibComp.AddPCBObject(Arc);
                end
                else if (LibComp <> nil) and (Kind = 'FILL') then
                begin
                    Fill := PCBServer.PCBObjectFactory(eFillObject, eNoDimension, eCreate_Default);
                    Fill.x1Location := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 1))));
                    Fill.y1Location := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 2))));
                    Fill.x2Location := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 3))));
                    Fill.y2Location := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 4))));
                    Fill.Rotation := SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 5)));
                    Fill.Layer := LayerId;
                    LibComp.AddPCBObject(Fill);
                end
                else if (LibComp <> nil) and (Kind = 'VIA') then
                begin
                    Via := PCBServer.PCBObjectFactory(eViaObject, eNoDimension, eCreate_Default);
                    Via.x := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 1))));
                    Via.y := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 2))));
                    Via.Size := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 3))));
                    Via.HoleSize := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 4))));
                    Via.LowLayer := LayerId;
                    Via.HighLayer := HighLayerId;
                    LibComp.AddPCBObject(Via);
                end
                else if (LibComp <> nil) and (Kind = 'REGION') then
                begin
                    Region := PCBServer.PCBObjectFactory(eRegionObject, eNoDimension, eCreate_Default);
                    Contour := PCBServer.PCBContourFactory;
                    V := 3;
                    while (Trim(GetFieldFromPipeString(Line, V)) <> '') do
                    begin
                        Contour.AddPoint(MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, V)))),
                                         MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, V + 1)))));
                        V := V + 2;
                    end;
                    Region.SetOutlineContour(Contour);
                    Region.Layer := LayerId;
                    Region.Kind := StrToInt(Trim(GetFieldFromPipeString(Line, 2)));
                    LibComp.AddPCBObject(Region);
                end
                else if (LibComp <> nil) and (Kind = 'TEXT') then
                begin
                    Text := PCBServer.PCBObjectFactory(eTextObject, eNoDimension, eCreate_Default);
                    Text.XLocation := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 1))));
                    Text.YLocation := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 2))));
                    Text.Size := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 3))));
                    Text.Width := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 4))));
                    Text.Layer := LayerId;
                    Text.MirrorFlag := (Trim(GetFieldFromPipeString(Line, 7)) = '1');
                    Text.UseTTFonts := (Trim(GetFieldFromPipeString(Line, 8)) = '1');
                    // <NL> placeholder carries embedded newlines through the
                    // line-based spec file
                    Text.Text := StringReplace(GetFieldFromPipeString(Line, 9), '<NL>', #13#10, REPLACEALL);
                    Text.Rotation := SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 5)));
                    // Optional justification: the point of the text at x|y
                    FieldValue := Trim(GetFieldFromPipeString(Line, 10));
                    Matched := False;
                    if (FieldValue <> '') then
                    begin
                        Matched := SetPcbTextJustification(Text, FieldValue);
                        if not Matched then
                            Problems.Add('"' + JSONEscapeString(LibComp.Name + ': unknown justification ' + FieldValue +
                                ' for TEXT, left without one') + '"');
                    end;
                    LibComp.AddPCBObject(Text);
                    // Its justified point is put at x|y when the footprint
                    // is complete
                    if Matched then
                        NeedSnap := True;
                end;
            except
                PrimErrors := PrimErrors + 1;
                if (Kind = 'FOOTPRINT') then
                    FailedArray.Add('"' + JSONEscapeString(Trim(GetFieldFromPipeString(Line, 1))) + '"');
            end;
        end;

        if NeedSnap then
            AnchorJustifiedTexts(PcbLib, LibComp);
        PCBServer.PostProcess;
        if (LibComp <> nil) and (PcbLib <> nil) then
        begin
            PcbLib.CurrentComponent := LibComp;
            PcbLib.Board.ViewManager_FullUpdate;
        end;
        if (CreatedCount + EditedCount > 0) and (PcbLib <> nil) then
            MarkDocumentModified(PcbLib.Board.FileName);

        AddJSONInteger(ResultProps, 'created', CreatedCount);
        AddJSONInteger(ResultProps, 'edited', EditedCount);
        AddJSONInteger(ResultProps, 'models_added', ModelCount);
        AddJSONInteger(ResultProps, 'primitive_errors', PrimErrors);
        if (FailedArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(FailedArray, 'failed'))
        else
            ResultProps.Add('"failed": []');
        if (Problems.Count > 0) then
            ResultProps.Add(BuildJSONArray(Problems, 'problems'))
        else
            ResultProps.Add('"problems": []');

        Result := BuildJSONObject(ResultProps);
    finally
        Lines.Free;
        FailedArray.Free;
        ResultProps.Free;
        Problems.Free;
        LayerNames.Free;
    end;
end;

// Get the graphic/copper primitives of footprints in a PCB library.
// FootprintName = '' -> inventory (per-footprint primitive counts);
// '*' -> full dump of every footprint; name -> dump that footprint.
// Coordinates in mils, layers as names, shapes/hole types as raw enum ints
// (pass-through symmetric with create_footprints_batch).
function GetFootprintPrimitives(ROOT_DIR: String; LibraryPath: String; FootprintName: String): String;
var
    PcbLib      : IPCB_Library;
    LibComp     : IPCB_LibComponent;
    GrpIter     : IPCB_GroupIterator;
    Prim        : IPCB_Primitive;
    ServerDoc   : IServerDocument;
    ResultProps : TStringList;
    FPArray     : TStringList;
    FPProps     : TStringList;
    PrimsArray  : TStringList;
    PrimProps   : TStringList;
    PointsArray : TStringList;
    PProps      : TStringList;
    Counts      : TStringList;
    OutputLines : TStringList;
    TypeName    : String;
    i, C, V     : Integer;
    Found       : Boolean;
    BodiesArray : TStringList;
    BodyProps   : TStringList;
    Model       : IPCB_Model;
    OX, OY      : Integer;
begin
    Result := '';

    if (LibraryPath <> '') then
    begin
        if not FileExists(LibraryPath) then
        begin
            Result := 'ERROR: Library file not found: ' + LibraryPath;
            Exit;
        end;
        // Never re-open an open document (reload discards unsaved changes)
        ServerDoc := OpenLibraryDocument('PcbLib', LibraryPath);
        if ServerDoc = Nil then
        begin
            Result := 'ERROR: Failed to open library: ' + LibraryPath;
            Exit;
        end;
    end;

    PcbLib := GetPcbLibSafe(0);
    if (PcbLib = nil) then
    begin
        Result := 'ERROR: No PCB library is open (provide library_path or open a .PcbLib)';
        Exit;
    end;

    ResultProps := TStringList.Create;
    FPArray := TStringList.Create;
    Found := False;

    try
        AddJSONProperty(ResultProps, 'library_name', ExtractFileName(PcbLib.Board.FileName));
        AddJSONProperty(ResultProps, 'library_path', PcbLib.Board.FileName);

        for C := 0 to PcbLib.ComponentCount - 1 do
        begin
            LibComp := PcbLib.GetComponent(C);

            if (FootprintName = '') then
            begin
                // Inventory mode
                Counts := TStringList.Create;
                FPProps := TStringList.Create;
                try
                    GrpIter := LibComp.GroupIterator_Create;
                    Prim := GrpIter.FirstPCBObject;
                    while (Prim <> nil) do
                    begin
                        case Prim.ObjectId of
                            ePadObject:           TypeName := 'pads';
                            eTrackObject:         TypeName := 'tracks';
                            eArcObject:           TypeName := 'arcs';
                            eFillObject:          TypeName := 'fills';
                            eTextObject:          TypeName := 'texts';
                            eRegionObject:        TypeName := 'regions';
                            eViaObject:           TypeName := 'vias';
                            eComponentBodyObject: TypeName := 'component_bodies';
                        else
                            TypeName := 'other';
                        end;
                        i := Counts.IndexOfName(TypeName);
                        if (i < 0) then
                            Counts.Add(TypeName + '=1')
                        else
                            Counts[i] := TypeName + '=' + IntToStr(StrToInt(Counts.ValueFromIndex[i]) + 1);
                        Prim := GrpIter.NextPCBObject;
                    end;
                    LibComp.GroupIterator_Destroy(GrpIter);

                    AddJSONProperty(FPProps, 'name', LibComp.Name);
                    AddJSONProperty(FPProps, 'description', LibComp.Description);
                    for i := 0 to Counts.Count - 1 do
                        AddJSONInteger(FPProps, Counts.Names[i], StrToInt(Counts.ValueFromIndex[i]));
                    FPArray.Add(BuildJSONObject(FPProps, 1));
                finally
                    Counts.Free;
                    FPProps.Free;
                end;
            end
            else if (FootprintName = '*') or (UpperCase(LibComp.Name) = UpperCase(FootprintName)) then
            begin
                // Dump mode
                Found := True;
                FPProps := TStringList.Create;
                PrimsArray := TStringList.Create;
                BodiesArray := TStringList.Create;
                try
                    AddJSONProperty(FPProps, 'footprint_name', LibComp.Name);
                    AddJSONProperty(FPProps, 'description', LibComp.Description);

                    // The footprint shown in the editor is held in library
                    // coordinates, offset by the library origin; report every
                    // footprint relative to its own origin
                    OX := 0;
                    OY := 0;
                    if (PcbLib.CurrentComponent <> nil) then
                        if SameFootprint(PcbLib.CurrentComponent, LibComp) then
                        begin
                            OX := PcbLib.Board.XOrigin;
                            OY := PcbLib.Board.YOrigin;
                        end;

                    GrpIter := LibComp.GroupIterator_Create;
                    Prim := GrpIter.FirstPCBObject;
                    while (Prim <> nil) do
                    begin
                        PrimProps := TStringList.Create;
                        try
                          // Armor: an unreadable primitive degrades to a
                          // reported entry instead of crashing the script
                          try
                            case Prim.ObjectId of
                                ePadObject:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'pad');
                                    AddJSONProperty(PrimProps, 'name', Prim.Name);
                                    AddJSONNumber(PrimProps, 'x', CoordToMils(Prim.x - OX));
                                    AddJSONNumber(PrimProps, 'y', CoordToMils(Prim.y - OY));
                                    AddJSONNumber(PrimProps, 'rotation', Prim.Rotation);
                                    AddJSONProperty(PrimProps, 'layer', Layer2String(Prim.Layer));
                                    AddJSONBoolean(PrimProps, 'plated', Prim.Plated);
                                    AddJSONInteger(PrimProps, 'mode', Prim.Mode);
                                    AddJSONNumber(PrimProps, 'top_x_size', CoordToMils(Prim.TopXSize));
                                    AddJSONNumber(PrimProps, 'top_y_size', CoordToMils(Prim.TopYSize));
                                    AddJSONInteger(PrimProps, 'top_shape', Prim.TopShape);
                                    AddJSONNumber(PrimProps, 'hole_size', CoordToMils(Prim.HoleSize));
                                    AddJSONInteger(PrimProps, 'hole_type', Prim.HoleType);
                                    AddJSONNumber(PrimProps, 'hole_width', CoordToMils(Prim.HoleWidth));
                                    AddJSONNumber(PrimProps, 'hole_rotation', Prim.HoleRotation);
                                    if (Prim.Mode <> ePadMode_Simple) then
                                    begin
                                        AddJSONNumber(PrimProps, 'mid_x_size', CoordToMils(Prim.MidXSize));
                                        AddJSONNumber(PrimProps, 'mid_y_size', CoordToMils(Prim.MidYSize));
                                        AddJSONInteger(PrimProps, 'mid_shape', Prim.MidShape);
                                        AddJSONNumber(PrimProps, 'bot_x_size', CoordToMils(Prim.BotXSize));
                                        AddJSONNumber(PrimProps, 'bot_y_size', CoordToMils(Prim.BotYSize));
                                        AddJSONInteger(PrimProps, 'bot_shape', Prim.BotShape);
                                    end;
                                    if (Prim.TopShape = eRoundedRectangular) then
                                        AddJSONInteger(PrimProps, 'corner_pct', Prim.StackCRPctOnLayer[eTopLayer]);
                                    AddJSONInteger(PrimProps, 'paste_mode', Prim.PasteMaskExpansionMode);
                                    AddJSONNumber(PrimProps, 'paste_expansion', CoordToMils(Prim.PasteMaskExpansion));
                                    AddJSONInteger(PrimProps, 'mask_mode', Prim.SolderMaskExpansionMode);
                                    AddJSONNumber(PrimProps, 'mask_expansion', CoordToMils(Prim.SolderMaskExpansion));
                                    AddJSONBoolean(PrimProps, 'locked', not Prim.Moveable);
                                end;
                                eTrackObject:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'track');
                                    AddJSONNumber(PrimProps, 'x1', CoordToMils(Prim.x1 - OX));
                                    AddJSONNumber(PrimProps, 'y1', CoordToMils(Prim.y1 - OY));
                                    AddJSONNumber(PrimProps, 'x2', CoordToMils(Prim.x2 - OX));
                                    AddJSONNumber(PrimProps, 'y2', CoordToMils(Prim.y2 - OY));
                                    AddJSONNumber(PrimProps, 'width', CoordToMils(Prim.Width));
                                    AddJSONProperty(PrimProps, 'layer', Layer2String(Prim.Layer));
                                end;
                                eArcObject:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'arc');
                                    AddJSONNumber(PrimProps, 'cx', CoordToMils(Prim.XCenter - OX));
                                    AddJSONNumber(PrimProps, 'cy', CoordToMils(Prim.YCenter - OY));
                                    AddJSONNumber(PrimProps, 'radius', CoordToMils(Prim.Radius));
                                    AddJSONNumber(PrimProps, 'start_angle', Prim.StartAngle);
                                    AddJSONNumber(PrimProps, 'end_angle', Prim.EndAngle);
                                    AddJSONNumber(PrimProps, 'width', CoordToMils(Prim.LineWidth));
                                    AddJSONProperty(PrimProps, 'layer', Layer2String(Prim.Layer));
                                end;
                                eFillObject:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'fill');
                                    AddJSONNumber(PrimProps, 'x1', CoordToMils(Prim.x1Location - OX));
                                    AddJSONNumber(PrimProps, 'y1', CoordToMils(Prim.y1Location - OY));
                                    AddJSONNumber(PrimProps, 'x2', CoordToMils(Prim.x2Location - OX));
                                    AddJSONNumber(PrimProps, 'y2', CoordToMils(Prim.y2Location - OY));
                                    AddJSONNumber(PrimProps, 'rotation', Prim.Rotation);
                                    AddJSONProperty(PrimProps, 'layer', Layer2String(Prim.Layer));
                                end;
                                eTextObject:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'text');
                                    AddJSONProperty(PrimProps, 'text', Prim.Text);
                                    // A justified text is held by its snap
                                    // point, as the Properties panel shows it
                                    if (PcbTextJustificationName(Prim) <> '') then
                                    begin
                                        AddJSONNumber(PrimProps, 'x', CoordToMils(Prim.SnapPointX - OX));
                                        AddJSONNumber(PrimProps, 'y', CoordToMils(Prim.SnapPointY - OY));
                                    end
                                    else
                                    begin
                                        AddJSONNumber(PrimProps, 'x', CoordToMils(Prim.XLocation - OX));
                                        AddJSONNumber(PrimProps, 'y', CoordToMils(Prim.YLocation - OY));
                                    end;
                                    AddJSONNumber(PrimProps, 'size', CoordToMils(Prim.Size));
                                    AddJSONNumber(PrimProps, 'width', CoordToMils(Prim.Width));
                                    AddJSONNumber(PrimProps, 'rotation', Prim.Rotation);
                                    AddJSONProperty(PrimProps, 'layer', Layer2String(Prim.Layer));
                                    AddJSONBoolean(PrimProps, 'mirror', Prim.MirrorFlag);
                                    AddJSONBoolean(PrimProps, 'ttf', Prim.UseTTFonts);
                                    if (PcbTextJustificationName(Prim) <> '') then
                                        AddJSONProperty(PrimProps, 'justification', PcbTextJustificationName(Prim));
                                end;
                                eRegionObject:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'region');
                                    AddJSONProperty(PrimProps, 'layer', Layer2String(Prim.Layer));
                                    AddJSONInteger(PrimProps, 'kind', Prim.Kind);
                                    PointsArray := TStringList.Create;
                                    try
                                        for V := 1 to Prim.MainContour.Count do
                                        begin
                                            PProps := TStringList.Create;
                                            try
                                                AddJSONNumber(PProps, 'x', CoordToMils(Prim.MainContour.x[V] - OX));
                                                AddJSONNumber(PProps, 'y', CoordToMils(Prim.MainContour.y[V] - OY));
                                                PointsArray.Add(BuildJSONObject(PProps, 3));
                                            finally
                                                PProps.Free;
                                            end;
                                        end;
                                        PrimProps.Add(BuildJSONArray(PointsArray, 'vertices', 2));
                                    finally
                                        PointsArray.Free;
                                    end;
                                    AddJSONInteger(PrimProps, 'hole_count', Prim.HoleCount);
                                end;
                                eViaObject:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'via');
                                    AddJSONNumber(PrimProps, 'x', CoordToMils(Prim.x - OX));
                                    AddJSONNumber(PrimProps, 'y', CoordToMils(Prim.y - OY));
                                    AddJSONNumber(PrimProps, 'size', CoordToMils(Prim.Size));
                                    AddJSONNumber(PrimProps, 'hole_size', CoordToMils(Prim.HoleSize));
                                    AddJSONProperty(PrimProps, 'low_layer', Layer2String(Prim.LowLayer));
                                    AddJSONProperty(PrimProps, 'high_layer', Layer2String(Prim.HighLayer));
                                end;
                                eComponentBodyObject:
                                begin
                                    // 3D bodies are models, not 2D primitives:
                                    // reported apart, so the graphics
                                    // round-trip is unchanged. The model's
                                    // rotations and Z offset are added by the
                                    // server from the saved file:
                                    // Model.GetState returns them through out
                                    // parameters, which DelphiScript never
                                    // receives.
                                    AddJSONProperty(PrimProps, 'type', '');
                                    BodyProps := TStringList.Create;
                                    try
                                        Model := Prim.Model;
                                        if (Model <> nil) then
                                        begin
                                            AddJSONProperty(BodyProps, 'model_file', Model.FileName);
                                            AddJSONBoolean(BodyProps, 'model_embedded', Model.Embed);
                                            AddJSONNumber(BodyProps, 'model_x', CoordToMils(Model.Origin.X - OX));
                                            AddJSONNumber(BodyProps, 'model_y', CoordToMils(Model.Origin.Y - OY));
                                        end
                                        else
                                            AddJSONProperty(BodyProps, 'model_file', '');
                                        AddJSONNumber(BodyProps, 'standoff_height', CoordToMils(Prim.StandoffHeight));
                                        AddJSONNumber(BodyProps, 'overall_height', CoordToMils(Prim.OverallHeight));
                                        AddJSONProperty(BodyProps, 'layer', Layer2String(Prim.Layer));
                                        BodiesArray.Add(BuildJSONObject(BodyProps, 2));
                                    finally
                                        BodyProps.Free;
                                    end;
                                end;
                            else
                            begin
                                AddJSONProperty(PrimProps, 'type', 'unknown');
                                AddJSONInteger(PrimProps, 'object_id', Prim.ObjectId);
                            end;
                            end;

                            if (PrimProps.Count > 0) then
                                if (Pos('"type": ""', PrimProps[0]) = 0) then
                                    PrimsArray.Add(BuildJSONObject(PrimProps, 1));
                          except
                            PrimProps.Clear;
                            AddJSONProperty(PrimProps, 'type', 'unreadable');
                            PrimsArray.Add(BuildJSONObject(PrimProps, 1));
                          end;
                        finally
                            PrimProps.Free;
                        end;

                        Prim := GrpIter.NextPCBObject;
                    end;
                    LibComp.GroupIterator_Destroy(GrpIter);

                    FPProps.Add(BuildJSONArray(PrimsArray, 'primitives', 1));
                    if (BodiesArray.Count > 0) then
                        FPProps.Add(BuildJSONArray(BodiesArray, 'bodies_3d', 1))
                    else
                        FPProps.Add('"bodies_3d": []');

                    if (FootprintName = '*') then
                        FPArray.Add(BuildJSONObject(FPProps, 1))
                    else
                        for i := 0 to FPProps.Count - 1 do
                            ResultProps.Add(FPProps[i]);
                finally
                    FPProps.Free;
                    PrimsArray.Free;
                    BodiesArray.Free;
                end;
            end;
        end;

        if (FootprintName = '') or (FootprintName = '*') then
        begin
            AddJSONInteger(ResultProps, 'footprint_count', FPArray.Count);
            ResultProps.Add(BuildJSONArray(FPArray, 'footprints', 1));
        end
        else if not Found then
        begin
            Result := 'ERROR: Footprint not found in library: ' + FootprintName;
            Exit;
        end;

        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONObject(ResultProps);
            Result := WriteJSONToFile(OutputLines, ROOT_DIR + '\temp_footprint_primitives.json');
        finally
            OutputLines.Free;
        end;
    finally
        ResultProps.Free;
        FPArray.Free;
    end;
end;


// Function to get all unique net names from the current PCB document
function GetAllNets(ROOT_DIR: String): String;
var
    Board       : IPCB_Board;
    Net         : IPCB_Net;
    Iterator    : IPCB_BoardIterator;
    NetsArray   : TStringList; 
    OutputLines : TStringList;
begin
    // Initialize empty array result in case no board is found
    Result := '[]';
    
    // Retrieve the current board
    Board := GetBoardSafe(0);
    if Board = nil then Exit;

    // Create array for storing unique nets
    NetsArray := TStringList.Create;
    // Set Duplicates property to prevent duplicate net names
    NetsArray.Duplicates := dupIgnore;
    NetsArray.Sorted := True;
    
    try
        // Create the iterator that will look for Net objects only
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eNetObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);

        // Search for Net objects and get their Net Name values
        Net := Iterator.FirstPCBObject;
        while (Net <> nil) do
        begin
            // Add each net name to the list, duplicates will be ignored
            NetsArray.Add('"' + JSONEscapeString(Net.Name) + '"');
            Net := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);
        
        // Build the final JSON array
        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONArray(NetsArray);
            Result := WriteJSONToFile(OutputLines, ROOT_DIR+'\temp_nets_data.json');
        finally
            OutputLines.Free;
        end;
    finally
        NetsArray.Free;
    end;
end;

// Function to create a net class and add nets to it
function CreateNetClass(ClassName: String; NetNames: TStringList): String;
var
    Board       : IPCB_Board;
    ClassExists : Boolean;
    NetClass    : IPCB_ObjectClass;
    ClassIterator : IPCB_BoardIterator;
    i           : Integer;
    ResultProps : TStringList;
    AddedCount  : Integer;
    BoardNets   : TStringList;
    Members     : TStringList;
    NotFound    : TStringList;
    Net         : IPCB_Net;
    NetIterator : IPCB_BoardIterator;
    NetIndex    : Integer;
    OutputLines : TStringList;
begin
    // Initialize result
    ResultProps := TStringList.Create;
    BoardNets := TStringList.Create;
    Members := TStringList.Create;
    NotFound := TStringList.Create;
    AddedCount := 0;
    ClassExists := False;
    
    try
        // Retrieve the current board
        Board := GetBoardSafe(0);
        if (Board = nil) then
        begin
            AddJSONBoolean(ResultProps, 'success', False);
            AddJSONProperty(ResultProps, 'error', 'No PCB document is currently active');
            
            OutputLines := TStringList.Create;
            try
                OutputLines.Text := BuildJSONObject(ResultProps);
                Result := OutputLines.Text;
            finally
                OutputLines.Free;
            end;
            Exit;
        end;
        
        // Search for existing class with the same name
        ClassIterator := Board.BoardIterator_Create;
        ClassIterator.SetState_FilterAll;
        ClassIterator.AddFilter_ObjectSet(MkSet(eClassObject));
        
        NetClass := ClassIterator.FirstPCBObject;
        while (NetClass <> nil) do
        begin
            if (NetClass.MemberKind = eClassMemberKind_Net) and (NetClass.Name = ClassName) then
            begin
                ClassExists := True;
                Break;
            end;
            NetClass := ClassIterator.NextPCBObject;
        end;
        
        // If class doesn't exist, create it
        if not ClassExists then
        begin
            PCBServer.PreProcess;
            NetClass := PCBServer.PCBClassFactoryByClassMember(eClassMemberKind_Net);
            NetClass.SuperClass := False;
            NetClass.Name := ClassName;
            Board.AddPCBObject(NetClass);
            PCBServer.PostProcess;
        end;
        
        // AddMemberByName returns nothing and takes any name, and IsMember
        // takes a net object: compare names. A net already in the class is
        // skipped (AddMemberByName would list it twice), and so is a name
        // the board has no net for.
        NetIterator := Board.BoardIterator_Create;
        NetIterator.AddFilter_ObjectSet(MkSet(eNetObject));
        NetIterator.AddFilter_LayerSet(AllLayers);
        NetIterator.AddFilter_Method(eProcessAll);
        Net := NetIterator.FirstPCBObject;
        while (Net <> nil) do
        begin
            BoardNets.Add(Net.Name);
            Net := NetIterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(NetIterator);

        i := 0;
        while (NetClass.MemberName[i] <> '') do
        begin
            Members.Add(NetClass.MemberName[i]);
            i := i + 1;
        end;

        // Add nets to the class
        PCBServer.PreProcess;
        for i := 0 to NetNames.Count - 1 do
        begin
            NetIndex := BoardNets.IndexOf(NetNames[i]);
            if (NetIndex < 0) then
                NotFound.Add('"' + JSONEscapeString(NetNames[i]) + '"')
            else if (Members.IndexOf(BoardNets[NetIndex]) < 0) then
            begin
                NetClass.AddMemberByName(BoardNets[NetIndex]);
                Members.Add(BoardNets[NetIndex]);
                AddedCount := AddedCount + 1;
            end;
        end;
        PCBServer.PostProcess;
        
        // Clean up iterator
        Board.BoardIterator_Destroy(ClassIterator);
        
        // Build result JSON
        AddJSONBoolean(ResultProps, 'success', True);
        AddJSONProperty(ResultProps, 'class_name', ClassName);
        AddJSONBoolean(ResultProps, 'class_created', not ClassExists);
        AddJSONInteger(ResultProps, 'nets_added', AddedCount);
        if (NotFound.Count > 0) then
            ResultProps.Add(BuildJSONArray(NotFound, 'nets_not_found'))
        else
            ResultProps.Add('"nets_not_found": []');
        
        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONObject(ResultProps);
            Result := OutputLines.Text;
        finally
            OutputLines.Free;
        end;
    finally
        ResultProps.Free;
        BoardNets.Free;
        Members.Free;
        NotFound.Free;
    end;
end;

// Name of an Altium dielectric type. Rigid-flex stacks can hold real
// dielectrics with type 0 (eNoDielectric), so callers decide whether a
// dielectric exists from its position and height, not from this type.
function StackupDielectricTypeName(DielectricType): String;
begin
    if DielectricType = eCore then
        Result := 'Core'
    else if DielectricType = ePrePreg then
        Result := 'PrePreg'
    else if DielectricType = eSurfaceMaterial then
        Result := 'Surface Material'
    else
        Result := 'Unspecified';
end;

// JSON for a surface dielectric (solder mask), or null when it has no height
function StackupSurfaceJSON(DielObj): String;
var
    Props : TStringList;
begin
    Result := 'null';
    if DielObj = nil then Exit;
    if DielObj.DielectricHeight <= 0 then Exit;

    Props := TStringList.Create;
    try
        AddJSONProperty(Props, 'type', StackupDielectricTypeName(DielObj.DielectricType));
        AddJSONProperty(Props, 'material', DielObj.DielectricMaterial);
        AddJSONNumber(Props, 'height_mils', DielObj.DielectricHeight / 10000);
        AddJSONNumber(Props, 'height_um', DielObj.DielectricHeight * 0.00254);
        AddJSONNumber(Props, 'dielectric_constant', DielObj.DielectricConstant);
        Result := Trim(BuildJSONObject(Props, 1));
    finally
        Props.Free;
    end;
end;

// JSON list of the dielectrics between two copper layers, top to bottom, or ''
// when there are not at least two. The upper layer's Dielectric gives them as
// one, their heights added up.
function StackupPliesJSON(TheLayerStack: IPCB_LayerStack_V7; UpperLayer: IPCB_LayerObject; LowerLayer: IPCB_LayerObject): String;
var
    LayerObject   : IPCB_LayerObject;
    DielectricIDs : TStringList;
    Plies         : TStringList;
    Props         : TStringList;
    LowerID       : String;
    Guard         : Integer;
begin
    Result := '';
    DielectricIDs := TStringList.Create;
    Plies := TStringList.Create;
    try
        LayerObject := TheLayerStack.First(eLayerClass_Dielectric);
        Guard := 0;
        while (LayerObject <> nil) and (Guard < 1000) do
        begin
            DielectricIDs.Add(IntToStr(LayerObject.V7_LayerID.ID));
            LayerObject := TheLayerStack.Next(eLayerClass_Dielectric, LayerObject);
            Guard := Guard + 1;
        end;

        LowerID := IntToStr(LowerLayer.V7_LayerID.ID);
        LayerObject := TheLayerStack.Next(eLayerClass_Physical, UpperLayer);
        Guard := 0;
        while (LayerObject <> nil) and (Guard < 1000) do
        begin
            if IntToStr(LayerObject.V7_LayerID.ID) = LowerID then Break;
            if DielectricIDs.IndexOf(IntToStr(LayerObject.V7_LayerID.ID)) >= 0 then
            begin
                Props := TStringList.Create;
                try
                    AddJSONProperty(Props, 'layer_name', LayerObject.Name);
                    AddJSONProperty(Props, 'type', StackupDielectricTypeName(LayerObject.DielectricType));
                    AddJSONProperty(Props, 'material', LayerObject.DielectricMaterial);
                    AddJSONNumber(Props, 'height_mils', LayerObject.DielectricHeight / 10000);
                    AddJSONNumber(Props, 'height_um', LayerObject.DielectricHeight * 0.00254);
                    AddJSONNumber(Props, 'dielectric_constant', LayerObject.DielectricConstant);
                    Plies.Add(Trim(BuildJSONObject(Props, 3)));
                finally
                    Props.Free;
                end;
            end;
            LayerObject := TheLayerStack.Next(eLayerClass_Physical, LayerObject);
            Guard := Guard + 1;
        end;

        if Plies.Count > 1 then
            Result := Trim(BuildJSONArray(Plies, 'dielectric_plies', 2));
    finally
        Plies.Free;
        DielectricIDs.Free;
    end;
end;

// Function to get detailed layer stackup information
function GetPCBLayerStackup(ROOT_DIR): String;
var
    Board           : IPCB_Board;
    TheLayerStack   : IPCB_LayerStack_V7;
    LayerObject     : IPCB_LayerObject;
    NextLayerObject : IPCB_LayerObject;
    DielObj         : IPCB_DielectricObject;
    PliesJSON       : String;
    StackupArray    : TStringList;
    LayerProps      : TStringList;
    OutputLines     : TStringList;
    TopSurface      : String;
    BottomSurface   : String;
    TotalThickness  : Double;
    SurfaceThickness: Double;
    LayerCount      : Integer;
    SubstackCount   : Integer;
begin
    Result := '';

    // Retrieve the current board
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := '{"error": "No PCB document is currently active"}';
        Exit;
    end;

    TheLayerStack := Board.LayerStack_V7;
    if (TheLayerStack = nil) then
    begin
        Result := '{"error": "Failed to retrieve layer stack"}';
        Exit;
    end;

    // Create arrays for stackup data
    StackupArray := TStringList.Create;
    TotalThickness := 0;
    SurfaceThickness := 0;
    LayerCount := 0;

    try
        // Walk the copper layers from top to bottom
        LayerObject := TheLayerStack.FirstLayer;
        while (LayerObject <> nil) do
        begin
            NextLayerObject := TheLayerStack.NextLayer(LayerObject);

            // Create layer properties
            LayerProps := TStringList.Create;
            try
                // Basic layer information
                AddJSONProperty(LayerProps, 'layer_name', LayerObject.Name);
                AddJSONProperty(LayerProps, 'layer_id', Layer2String(LayerObject.LayerID));
                AddJSONProperty(LayerProps, 'material_type', 'Copper');
                AddJSONNumber(LayerProps, 'copper_thickness_mils', LayerObject.CopperThickness / 10000);
                AddJSONNumber(LayerProps, 'copper_thickness_um', LayerObject.CopperThickness * 0.00254);

                // Add copper thickness to total
                TotalThickness := TotalThickness + (LayerObject.CopperThickness / 10000);

                // The dielectric below this layer. The last copper layer has
                // none in the stack, though its object can keep a stale height.
                DielObj := LayerObject.Dielectric;
                if (NextLayerObject <> nil) and (DielObj.DielectricHeight > 0) then
                begin
                    AddJSONProperty(LayerProps, 'dielectric_type', StackupDielectricTypeName(DielObj.DielectricType));
                    AddJSONProperty(LayerProps, 'dielectric_material', DielObj.DielectricMaterial);
                    AddJSONNumber(LayerProps, 'dielectric_height_mils', DielObj.DielectricHeight / 10000);
                    AddJSONNumber(LayerProps, 'dielectric_height_um', DielObj.DielectricHeight * 0.00254);
                    AddJSONNumber(LayerProps, 'dielectric_constant', DielObj.DielectricConstant);

                    // More than one dielectric down to the next copper layer:
                    // DielObj holds them as one, so list each
                    PliesJSON := StackupPliesJSON(TheLayerStack, LayerObject, NextLayerObject);
                    if PliesJSON <> '' then
                        LayerProps.Add(PliesJSON);

                    // Add dielectric thickness to total
                    TotalThickness := TotalThickness + (DielObj.DielectricHeight / 10000);
                end
                else
                begin
                    AddJSONProperty(LayerProps, 'dielectric_type', 'No Dielectric');
                    AddJSONProperty(LayerProps, 'dielectric_material', '');
                    AddJSONNumber(LayerProps, 'dielectric_height_mils', 0);
                    AddJSONNumber(LayerProps, 'dielectric_height_um', 0);
                    AddJSONNumber(LayerProps, 'dielectric_constant', 0);
                end;

                // Add layer order
                AddJSONInteger(LayerProps, 'layer_order', LayerCount + 1);

                // Add to stackup array
                StackupArray.Add(BuildJSONObject(LayerProps, 1));
                LayerCount := LayerCount + 1;
            finally
                LayerProps.Free;
            end;

            LayerObject := NextLayerObject;
        end;

        // Solder mask on the outer faces
        TopSurface := StackupSurfaceJSON(TheLayerStack.DielectricTop);
        BottomSurface := StackupSurfaceJSON(TheLayerStack.DielectricBottom);
        if TopSurface <> 'null' then
            SurfaceThickness := SurfaceThickness + (TheLayerStack.DielectricTop.DielectricHeight / 10000);
        if BottomSurface <> 'null' then
            SurfaceThickness := SurfaceThickness + (TheLayerStack.DielectricBottom.DielectricHeight / 10000);

        // More than one substack means rigid-flex: these figures are the
        // board's master stack, and a given region may use only part of it
        SubstackCount := 1;
        try
            SubstackCount := Board.MasterLayerStack.SubstackCount;
        except
            SubstackCount := 1;
        end;

        // Create final stackup object with summary
        LayerProps := TStringList.Create;
        try
            AddJSONInteger(LayerProps, 'total_layers', LayerCount);
            AddJSONNumber(LayerProps, 'total_thickness_mils', TotalThickness + SurfaceThickness);
            AddJSONNumber(LayerProps, 'total_thickness_mm', (TotalThickness + SurfaceThickness) * 0.0254);
            AddJSONNumber(LayerProps, 'thickness_without_soldermask_mils', TotalThickness);
            AddJSONNumber(LayerProps, 'thickness_without_soldermask_mm', TotalThickness * 0.0254);
            AddJSONInteger(LayerProps, 'substack_count', SubstackCount);
            AddJSONProperty(LayerProps, 'board_name', ExtractFileName(Board.FileName));
            LayerProps.Add('"top_surface_dielectric": ' + TopSurface);
            LayerProps.Add('"bottom_surface_dielectric": ' + BottomSurface);

            // Add the layers array
            LayerProps.Add(BuildJSONArray(StackupArray, 'layers'));

            // Build the final JSON
            OutputLines := TStringList.Create;
            try
                OutputLines.Text := BuildJSONObject(LayerProps);
                Result := WriteJSONToFile(OutputLines, ROOT_DIR+'\temp_stackup_data.json');
            finally
                OutputLines.Free;
            end;
        finally
            LayerProps.Free;
        end;
    finally
        StackupArray.Free;
    end;
end;

// Function to get all layer information from the PCB
function GetPCBLayers(ROOT_DIR: String): String;
var
    Board           : IPCB_Board;
    TheLayerStack   : IPCB_LayerStack_V7;
    LayerObj        : IPCB_LayerObject;
    MechLayer       : IPCB_MechanicalLayer;
    AllLayersArray  : TStringList;
    CopperArray     : TStringList;
    MechArray       : TStringList;
    OtherArray      : TStringList;
    LayerProps      : TStringList;
    i               : Integer;
    OutputLines     : TStringList;
begin
    Result := '';

    // Retrieve the current board
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := '[]';
        Exit;
    end;
    
    // Get the layer stack
    TheLayerStack := Board.LayerStack_V7;
    if (TheLayerStack = nil) then
    begin
        Result := '[]';
        Exit;
    end;

    // Create arrays for different layer categories
    AllLayersArray := TStringList.Create;
    CopperArray := TStringList.Create;
    MechArray := TStringList.Create;
    OtherArray := TStringList.Create;
    
    try
        // Process copper (electrical) layers
        LayerObj := TheLayerStack.FirstLayer;
        while (LayerObj <> nil) do
        begin
            // Create layer properties
            LayerProps := TStringList.Create;
            try
                // Add properties
                AddJSONProperty(LayerProps, 'name', LayerObj.Name);
                AddJSONProperty(LayerProps, 'layer_id', IntToStr(LayerObj.V6_LayerID));
                AddJSONProperty(LayerProps, 'layer_type', 'copper');

                if LayerSet.SignalLayers.Contains(LayerObj.V6_LayerID) then
                    AddJSONProperty(LayerProps, 'is_signal', 'true', False)
                else
                    AddJSONProperty(LayerProps, 'is_signal', 'false', False);

                if not LayerSet.SignalLayers.Contains(LayerObj.V6_LayerID) then
                    AddJSONProperty(LayerProps, 'is_plane', 'true', False)
                else
                    AddJSONProperty(LayerProps, 'is_plane', 'false', False);

                AddJSONBoolean(LayerProps, 'is_displayed', LayerObj.IsDisplayed[Board]);
                AddJSONBoolean(LayerProps, 'is_enabled', True);
                AddJSONProperty(LayerProps, 'color', ColorToString(Board.LayerColor[LayerObj.LayerID]));
                
                // Add to copper array
                CopperArray.Add(BuildJSONObject(LayerProps, 1));
            finally
                LayerProps.Free;
            end;
            
            LayerObj := TheLayerStack.NextLayer(LayerObj);
        end;
        
        // Process mechanical layers. Keyed by the layer number: V6 ids only
        // reach Mechanical 16, and every layer above reads 72 (#32)
        for i := 1 to MAX_MECH_LAYERS do
        begin
            MechLayer := TheLayerStack.LayerObject_V7[ILayer.MechanicalLayer(i)];

            if (MechLayer <> nil) and MechLayer.MechanicalLayerEnabled then
            begin
                // Create layer properties
                LayerProps := TStringList.Create;
                try
                    // Add properties
                    AddJSONProperty(LayerProps, 'name', MechLayer.Name);
                    AddJSONProperty(LayerProps, 'layer_id', IntToStr(ILayer.MechanicalLayer(i)));
                    AddJSONProperty(LayerProps, 'layer_type', 'mechanical');
                    AddJSONProperty(LayerProps, 'mechanical_number', IntToStr(i));
                    AddJSONBoolean(LayerProps, 'is_displayed', MechLayer.IsDisplayed[Board]);
                    AddJSONBoolean(LayerProps, 'is_enabled', MechLayer.MechanicalLayerEnabled);
                    AddJSONBoolean(LayerProps, 'link_to_sheet', MechLayer.LinkToSheet);
                    AddJSONBoolean(LayerProps, 'is_paired', Board.MechanicalPairs.LayerUsed(ILayer.MechanicalLayer(i)));
                    AddJSONProperty(LayerProps, 'color', ColorToString(PCBServer.SystemOptions.LayerColors[ILayer.MechanicalLayer(i)]));
                    
                    // If layer is paired, add the pair information
                    if Board.MechanicalPairs.LayerUsed(ILayer.MechanicalLayer(i)) then
                    begin
                        // Could add pair info here if Altium API provides it
                    end;
                    
                    // Add to mechanical array
                    MechArray.Add(BuildJSONObject(LayerProps, 1));
                finally
                    LayerProps.Free;
                end;
            end;
        end;
        
        // Process other special layers
        // Top Overlay
        LayerProps := TStringList.Create;
        try
            AddJSONProperty(LayerProps, 'name', 'Top Overlay');
            AddJSONProperty(LayerProps, 'layer_id', IntToStr(String2Layer('Top Overlay')));
            AddJSONProperty(LayerProps, 'layer_type', 'special');
            AddJSONProperty(LayerProps, 'special_type', 'overlay');
            AddJSONBoolean(LayerProps, 'is_displayed', Board.LayerIsDisplayed[String2Layer('Top Overlay')]);
            AddJSONProperty(LayerProps, 'color', ColorToString(Board.LayerColor[String2Layer('Top Overlay')]));
            OtherArray.Add(BuildJSONObject(LayerProps, 1));
        finally
            LayerProps.Free;
        end;
        
        // Bottom Overlay
        LayerProps := TStringList.Create;
        try
            AddJSONProperty(LayerProps, 'name', 'Bottom Overlay');
            AddJSONProperty(LayerProps, 'layer_id', IntToStr(String2Layer('Bottom Overlay')));
            AddJSONProperty(LayerProps, 'layer_type', 'special');
            AddJSONProperty(LayerProps, 'special_type', 'overlay');
            AddJSONBoolean(LayerProps, 'is_displayed', Board.LayerIsDisplayed[String2Layer('Bottom Overlay')]);
            AddJSONProperty(LayerProps, 'color', ColorToString(Board.LayerColor[String2Layer('Bottom Overlay')]));
            OtherArray.Add(BuildJSONObject(LayerProps, 1));
        finally
            LayerProps.Free;
        end;
        
        // Top Solder Mask
        LayerProps := TStringList.Create;
        try
            AddJSONProperty(LayerProps, 'name', 'Top Solder Mask');
            AddJSONProperty(LayerProps, 'layer_id', IntToStr(String2Layer('Top Solder Mask')));
            AddJSONProperty(LayerProps, 'layer_type', 'special');
            AddJSONProperty(LayerProps, 'special_type', 'solder_mask');
            AddJSONBoolean(LayerProps, 'is_displayed', Board.LayerIsDisplayed[String2Layer('Top Solder Mask')]);
            AddJSONProperty(LayerProps, 'color', ColorToString(Board.LayerColor[String2Layer('Top Solder Mask')]));
            OtherArray.Add(BuildJSONObject(LayerProps, 1));
        finally
            LayerProps.Free;
        end;
        
        // Bottom Solder Mask
        LayerProps := TStringList.Create;
        try
            AddJSONProperty(LayerProps, 'name', 'Bottom Solder Mask');
            AddJSONProperty(LayerProps, 'layer_id', IntToStr(String2Layer('Bottom Solder Mask')));
            AddJSONProperty(LayerProps, 'layer_type', 'special');
            AddJSONProperty(LayerProps, 'special_type', 'solder_mask');
            AddJSONBoolean(LayerProps, 'is_displayed', Board.LayerIsDisplayed[String2Layer('Bottom Solder Mask')]);
            AddJSONProperty(LayerProps, 'color', ColorToString(Board.LayerColor[String2Layer('Bottom Solder Mask')]));
            OtherArray.Add(BuildJSONObject(LayerProps, 1));
        finally
            LayerProps.Free;
        end;
        
        // Top Paste
        LayerProps := TStringList.Create;
        try
            AddJSONProperty(LayerProps, 'name', 'Top Paste');
            AddJSONProperty(LayerProps, 'layer_id', IntToStr(String2Layer('Top Paste')));
            AddJSONProperty(LayerProps, 'layer_type', 'special');
            AddJSONProperty(LayerProps, 'special_type', 'paste');
            AddJSONBoolean(LayerProps, 'is_displayed', Board.LayerIsDisplayed[String2Layer('Top Paste')]);
            AddJSONProperty(LayerProps, 'color', ColorToString(Board.LayerColor[String2Layer('Top Paste')]));
            OtherArray.Add(BuildJSONObject(LayerProps, 1));
        finally
            LayerProps.Free;
        end;
        
        // Bottom Paste
        LayerProps := TStringList.Create;
        try
            AddJSONProperty(LayerProps, 'name', 'Bottom Paste');
            AddJSONProperty(LayerProps, 'layer_id', IntToStr(String2Layer('Bottom Paste')));
            AddJSONProperty(LayerProps, 'layer_type', 'special');
            AddJSONProperty(LayerProps, 'special_type', 'paste');
            AddJSONBoolean(LayerProps, 'is_displayed', Board.LayerIsDisplayed[String2Layer('Bottom Paste')]);
            AddJSONProperty(LayerProps, 'color', ColorToString(Board.LayerColor[String2Layer('Bottom Paste')]));
            OtherArray.Add(BuildJSONObject(LayerProps, 1));
        finally
            LayerProps.Free;
        end;
        
        // Drill Guide
        LayerProps := TStringList.Create;
        try
            AddJSONProperty(LayerProps, 'name', 'Drill Guide');
            AddJSONProperty(LayerProps, 'layer_id', IntToStr(String2Layer('Drill Guide')));
            AddJSONProperty(LayerProps, 'layer_type', 'special');
            AddJSONProperty(LayerProps, 'special_type', 'drill');
            AddJSONBoolean(LayerProps, 'is_displayed', Board.LayerIsDisplayed[String2Layer('Drill Guide')]);
            AddJSONProperty(LayerProps, 'color', ColorToString(Board.LayerColor[String2Layer('Drill Guide')]));
            OtherArray.Add(BuildJSONObject(LayerProps, 1));
        finally
            LayerProps.Free;
        end;
        
        // Drill Drawing
        LayerProps := TStringList.Create;
        try
            AddJSONProperty(LayerProps, 'name', 'Drill Drawing');
            AddJSONProperty(LayerProps, 'layer_id', IntToStr(String2Layer('Drill Drawing')));
            AddJSONProperty(LayerProps, 'layer_type', 'special');
            AddJSONProperty(LayerProps, 'special_type', 'drill');
            AddJSONBoolean(LayerProps, 'is_displayed', Board.LayerIsDisplayed[String2Layer('Drill Drawing')]);
            AddJSONProperty(LayerProps, 'color', ColorToString(Board.LayerColor[String2Layer('Drill Drawing')]));
            OtherArray.Add(BuildJSONObject(LayerProps, 1));
        finally
            LayerProps.Free;
        end;
        
        // Multi Layer
        LayerProps := TStringList.Create;
        try
            AddJSONProperty(LayerProps, 'name', 'Multi Layer');
            AddJSONProperty(LayerProps, 'layer_id', IntToStr(String2Layer('Multi Layer')));
            AddJSONProperty(LayerProps, 'layer_type', 'special');
            AddJSONProperty(LayerProps, 'special_type', 'multi');
            AddJSONBoolean(LayerProps, 'is_displayed', Board.LayerIsDisplayed[String2Layer('Multi Layer')]);
            AddJSONProperty(LayerProps, 'color', ColorToString(Board.LayerColor[String2Layer('Multi Layer')]));
            OtherArray.Add(BuildJSONObject(LayerProps, 1));
        finally
            LayerProps.Free;
        end;
        
        // Keep Out Layer
        LayerProps := TStringList.Create;
        try
            AddJSONProperty(LayerProps, 'name', 'Keep Out Layer');
            AddJSONProperty(LayerProps, 'layer_id', IntToStr(String2Layer('Keep Out Layer')));
            AddJSONProperty(LayerProps, 'layer_type', 'special');
            AddJSONProperty(LayerProps, 'special_type', 'keepout');
            AddJSONBoolean(LayerProps, 'is_displayed', Board.LayerIsDisplayed[String2Layer('Keep Out Layer')]);
            AddJSONProperty(LayerProps, 'color', ColorToString(Board.LayerColor[String2Layer('Keep Out Layer')]));
            OtherArray.Add(BuildJSONObject(LayerProps, 1));
        finally
            LayerProps.Free;
        end;
        
        // Add additional info for the complete layer response
        LayerProps := TStringList.Create;
        try
            // Add summary information
            AddJSONInteger(LayerProps, 'copper_layers_count', TheLayerStack.LayersInStackCount);
            AddJSONInteger(LayerProps, 'signal_layers_count', TheLayerStack.SignalLayerCount);
            AddJSONInteger(LayerProps, 'internal_planes_count', TheLayerStack.LayersInStackCount - TheLayerStack.SignalLayerCount);
            
            // The enabled mechanical layers listed above. (Counting with the
            // loop's own variable reported 33 whatever the board had.)
            AddJSONInteger(LayerProps, 'mechanical_layers_count', MechArray.Count);
            
            // Add the layer arrays
            LayerProps.Add(BuildJSONArray(CopperArray, 'copper_layers'));
            LayerProps.Add(BuildJSONArray(MechArray, 'mechanical_layers'));
            LayerProps.Add(BuildJSONArray(OtherArray, 'special_layers'));
            
            // Build the final JSON
            OutputLines := TStringList.Create;
            try
                OutputLines.Text := BuildJSONObject(LayerProps);
                Result := WriteJSONToFile(OutputLines, ROOT_DIR+'\temp_layers_data.json');
            finally
                OutputLines.Free;
            end;
        finally
            LayerProps.Free;
        end;
    finally
        AllLayersArray.Free;
        CopperArray.Free;
        MechArray.Free;
        OtherArray.Free;
    end;
end;

// Function to set layer visibility (only specified layers visible)
// Function to set layer visibility with two modes:
// - visible=true: Show only specified layers, hide all others
// - visible=false: Hide specified layers, leave others unchanged
function SetPCBLayerVisibility(LayerNamesList: TStringList; Visible: Boolean; Exclusive: Boolean): String;
var
    Board          : IPCB_Board;
    TheLayerStack  : IPCB_LayerStack_V7;
    LayerObj       : IPCB_LayerObject;
    MechLayer      : IPCB_MechanicalLayer;
    ResultProps    : TStringList;
    OutputLines    : TStringList;
    i, j           : Integer;
    LayerName      : String;
    LayerID        : TLayer;
    FoundCount     : Integer;
    NotFoundList   : TStringList;
    FoundLayers    : TStringList;
    MechFound      : Boolean;
begin
    // Retrieve the current board
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := '{"success": false, "error": "No PCB document is currently active"}';
        Exit;
    end;
    
    // Get the layer stack
    TheLayerStack := Board.LayerStack_V7;
    if (TheLayerStack = nil) then
    begin
        Result := '{"success": false, "error": "Failed to retrieve layer stack"}';
        Exit;
    end;
    
    // Create lists for tracking results
    ResultProps := TStringList.Create;
    NotFoundList := TStringList.Create;
    FoundLayers := TStringList.Create;
    FoundCount := 0;
    
    try
        // First phase: identify all specified layers
        for i := 0 to LayerNamesList.Count - 1 do
        begin
            LayerName := LayerNamesList[i];
            
            // Try to find the layer by name
            // First check special layers (since they have specific names)
            if (LayerName = 'Top Overlay') or 
               (LayerName = 'Bottom Overlay') or
               (LayerName = 'Top Solder Mask') or
               (LayerName = 'Bottom Solder Mask') or
               (LayerName = 'Top Paste') or
               (LayerName = 'Bottom Paste') or
               (LayerName = 'Drill Guide') or
               (LayerName = 'Drill Drawing') or
               (LayerName = 'Multi Layer') or
               (LayerName = 'Keep Out Layer') then
            begin
                // Get layer ID from name
                LayerID := String2Layer(LayerName);
                if (LayerID <> eNoLayer) then
                begin
                    FoundLayers.Add(IntToStr(LayerID));
                    FoundCount := FoundCount + 1;
                end
                else
                    NotFoundList.Add('"' + JSONEscapeString(LayerName) + '"');
                
                continue;
            end;
            
            // Check copper layers
            LayerObj := TheLayerStack.FirstLayer;
            j := 1;
            
            while (LayerObj <> nil) do
            begin
                if (LayerObj.Name = LayerName) then
                begin
                    FoundLayers.Add(IntToStr(LayerObj.V6_LayerID));
                    FoundCount := FoundCount + 1;
                    break;
                end;
                
                Inc(j);
                LayerObj := TheLayerStack.NextLayer(LayerObj);
            end;
            
            // If we found the layer in copper layers, continue to next layer name
            if (LayerObj <> nil) then
                continue;
            
            // Check mechanical layers (they can have custom names). Keyed by
            // layer number, as their V6 ids repeat above Mechanical 16
            MechFound := False;
            for j := 1 to MAX_MECH_LAYERS do
            begin
                MechLayer := TheLayerStack.LayerObject_V7[ILayer.MechanicalLayer(j)];
                
                if (MechLayer <> nil) and MechLayer.MechanicalLayerEnabled and (MechLayer.Name = LayerName) then
                begin
                    FoundLayers.Add(IntToStr(ILayer.MechanicalLayer(j)));
                    FoundCount := FoundCount + 1;
                    MechFound := True;
                    break;
                end;
            end;
            
            // If we've checked all layer types and didn't find a match, add to not found list
            if not MechFound then
                NotFoundList.Add('"' + JSONEscapeString(LayerName) + '"');
        end;
        
        // Second phase: set visibility for all layers based on mode
        if Visible and Exclusive then
        begin
            // Show only the specified layers, hide all others
            
            // For copper layers
            LayerObj := TheLayerStack.FirstLayer;
            while (LayerObj <> nil) do
            begin
                // Check if this layer is in our found list
                if (FoundLayers.IndexOf(IntToStr(LayerObj.V6_LayerID)) >= 0) then
                    LayerObj.IsDisplayed[Board] := True
                else
                    LayerObj.IsDisplayed[Board] := False;
                
                LayerObj := TheLayerStack.NextLayer(LayerObj);
            end;
            
            // For mechanical layers
            for j := 1 to MAX_MECH_LAYERS do
            begin
                MechLayer := TheLayerStack.LayerObject_V7[ILayer.MechanicalLayer(j)];
                
                if (MechLayer <> nil) and MechLayer.MechanicalLayerEnabled then
                begin
                    if (FoundLayers.IndexOf(IntToStr(ILayer.MechanicalLayer(j))) >= 0) then
                        MechLayer.IsDisplayed[Board] := True
                    else
                        MechLayer.IsDisplayed[Board] := False;
                end;
            end;
            
            // For special layers
            for j := 1 to 10 do
            begin
                case j of
                    1: LayerID := String2Layer('Top Overlay');
                    2: LayerID := String2Layer('Bottom Overlay');
                    3: LayerID := String2Layer('Top Solder Mask');
                    4: LayerID := String2Layer('Bottom Solder Mask');
                    5: LayerID := String2Layer('Top Paste');
                    6: LayerID := String2Layer('Bottom Paste');
                    7: LayerID := String2Layer('Drill Guide');
                    8: LayerID := String2Layer('Drill Drawing');
                    9: LayerID := String2Layer('Multi Layer');
                    10: LayerID := String2Layer('Keep Out Layer');
                end;
                
                if (FoundLayers.IndexOf(IntToStr(LayerID)) >= 0) then
                    Board.LayerIsDisplayed[LayerID] := True
                else
                    Board.LayerIsDisplayed[LayerID] := False;
            end;
        end
        else
        begin
            // Show or hide only the specified layers, leave others unchanged
            
            // For copper layers
            LayerObj := TheLayerStack.FirstLayer;
            while (LayerObj <> nil) do
            begin
                // Check if this layer is in our found list
                if (FoundLayers.IndexOf(IntToStr(LayerObj.V6_LayerID)) >= 0) then
                    LayerObj.IsDisplayed[Board] := Visible;
                
                LayerObj := TheLayerStack.NextLayer(LayerObj);
            end;
            
            // For mechanical layers
            for j := 1 to MAX_MECH_LAYERS do
            begin
                MechLayer := TheLayerStack.LayerObject_V7[ILayer.MechanicalLayer(j)];
                
                if (MechLayer <> nil) and MechLayer.MechanicalLayerEnabled then
                begin
                    if (FoundLayers.IndexOf(IntToStr(ILayer.MechanicalLayer(j))) >= 0) then
                        MechLayer.IsDisplayed[Board] := Visible;
                end;
            end;
            
            // For special layers
            for j := 1 to 10 do
            begin
                case j of
                    1: LayerID := String2Layer('Top Overlay');
                    2: LayerID := String2Layer('Bottom Overlay');
                    3: LayerID := String2Layer('Top Solder Mask');
                    4: LayerID := String2Layer('Bottom Solder Mask');
                    5: LayerID := String2Layer('Top Paste');
                    6: LayerID := String2Layer('Bottom Paste');
                    7: LayerID := String2Layer('Drill Guide');
                    8: LayerID := String2Layer('Drill Drawing');
                    9: LayerID := String2Layer('Multi Layer');
                    10: LayerID := String2Layer('Keep Out Layer');
                end;
                
                if (FoundLayers.IndexOf(IntToStr(LayerID)) >= 0) then
                    Board.LayerIsDisplayed[LayerID] := Visible;
            end;
        end;
        
        // Update the display
        Board.ViewManager_FullUpdate;
        Board.ViewManager_UpdateLayerTabs;
        
        // Create result JSON
        AddJSONBoolean(ResultProps, 'success', True);
        AddJSONInteger(ResultProps, 'updated_count', FoundCount);
        
        // Add missing layers array
        if (NotFoundList.Count > 0) then
            ResultProps.Add(BuildJSONArray(NotFoundList, 'not_found_layers'))
        else
            ResultProps.Add('"not_found_layers": []');
        
        // Build final JSON
        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONObject(ResultProps);
            Result := OutputLines.Text;
        finally
            OutputLines.Free;
        end;
    finally
        ResultProps.Free;
        NotFoundList.Free;
        FoundLayers.Free;
    end;
end;

// A value of create_pcb_rule's "key=value" list, or Default when absent
function RuleValue(Values: TStringList; Key: String; Default: Integer): Integer;
var
    i : Integer;
begin
    Result := Default;
    i := Values.IndexOfName(Key);
    if i >= 0 then Result := StrToInt(Values.ValueFromIndex[i]);
end;

function RuleHasValue(Values: TStringList; Key: String): Boolean;
begin
    Result := Values.IndexOfName(Key) >= 0;
end;

// How many rules of Kind are on Board besides Rule
function OtherRulesOfKind(Board: IPCB_Board; Rule: IPCB_Rule): Integer;
var
    Iterator : IPCB_BoardIterator;
    Other    : IPCB_Rule;
begin
    Result := 0;
    Iterator := Board.BoardIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eRuleObject));
    Iterator.AddFilter_LayerSet(AllLayers);
    Iterator.AddFilter_Method(eProcessAll);
    Other := Iterator.FirstPCBObject;
    while Other <> nil do
    begin
        if (Other.RuleKind = Rule.RuleKind) and (UpperCase(Other.Name) <> UpperCase(Rule.Name)) then
            Result := Result + 1;
        Other := Iterator.NextPCBObject;
    end;
    Board.BoardIterator_Destroy(Iterator);
end;

// The rule named Name on Board, or nil
function FindRuleByName(Board: IPCB_Board; Name: String): IPCB_Rule;
var
    Iterator : IPCB_BoardIterator;
    Rule     : IPCB_Rule;
begin
    Result := nil;
    Iterator := Board.BoardIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eRuleObject));
    Iterator.AddFilter_LayerSet(AllLayers);
    Iterator.AddFilter_Method(eProcessAll);
    Rule := Iterator.FirstPCBObject;
    while (Rule <> nil) and (Result = nil) do
    begin
        if UpperCase(Rule.Name) = UpperCase(Name) then Result := Rule;
        Rule := Iterator.NextPCBObject;
    end;
    Board.BoardIterator_Destroy(Iterator);
end;

// Add a design rule to the focused board. Values holds "key=value" lines in
// internal units (counts for entries, a word for connect_style), already
// checked by the server for this kind. Constraint properties are only
// reachable through a variable of the rule's own interface, hence one
// variable per kind. Every value is read back into the result: Descriptor
// shows what Altium actually stored.
function CreatePCBRule(Kind: String; Name: String; Scope1: String; Scope2: String; Comment: String;
                       Values: TStringList; Replace: Boolean): String;
var
    Board    : IPCB_Board;
    Existing : IPCB_Rule;
    Rule     : IPCB_Rule;
    Clear    : IPCB_ClearanceConstraint;
    Width    : IPCB_MaxMinWidthConstraint;
    Hole     : IPCB_MaxMinHoleSizeConstraint;
    Via      : IPCB_RoutingViaStyleRule;
    SMask    : IPCB_SolderMaskExpansionRule;
    PMask    : IPCB_PasteMaskExpansionRule;
    Connect  : IPCB_PolygonConnectStyleRule;
    L        : Integer;
    Style    : String;
    Props    : TStringList;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;
    Existing := FindRuleByName(Board, Name);
    if (Existing <> nil) and (not Replace) then
    begin
        Result := 'ERROR: A rule named ' + Name + ' already exists (' + Existing.Descriptor +
                  '). Pass replace=true to replace it, or choose another name';
        Exit;
    end;

    Rule := nil;
    if Kind = 'clearance' then
    begin
        Clear := PCBServer.PCBRuleFactory(eRule_Clearance);
        Clear.Gap := RuleValue(Values, 'gap', 0);
        Rule := Clear;
    end
    else if Kind = 'width' then
    begin
        Width := PCBServer.PCBRuleFactory(eRule_MaxMinWidth);
        // Width is per layer; set it on every signal layer
        for L := eTopLayer to eBottomLayer do
        begin
            Width.MinWidth(L) := RuleValue(Values, 'min', 0);
            Width.MaxWidth(L) := RuleValue(Values, 'max', 0);
            Width.FavoredWidth(L) := RuleValue(Values, 'preferred', 0);
        end;
        Rule := Width;
    end
    else if Kind = 'hole_size' then
    begin
        Hole := PCBServer.PCBRuleFactory(eRule_MaxMinHoleSize);
        Hole.MinLimit := RuleValue(Values, 'min', 0);
        Hole.MaxLimit := RuleValue(Values, 'max', 0);
        Rule := Hole;
    end
    else if Kind = 'routing_via' then
    begin
        Via := PCBServer.PCBRuleFactory(eRule_RoutingViaStyle);
        Via.MinWidth := RuleValue(Values, 'min_diameter', 0);
        Via.MaxWidth := RuleValue(Values, 'max_diameter', 0);
        Via.PreferedWidth := RuleValue(Values, 'preferred_diameter', 0);
        Via.MinHoleWidth := RuleValue(Values, 'min_hole', 0);
        Via.MaxHoleWidth := RuleValue(Values, 'max_hole', 0);
        Via.PreferedHoleWidth := RuleValue(Values, 'preferred_hole', 0);
        Rule := Via;
    end
    else if Kind = 'solder_mask_expansion' then
    begin
        SMask := PCBServer.PCBRuleFactory(eRule_SolderMaskExpansion);
        SMask.Expansion := RuleValue(Values, 'expansion', 0);
        Rule := SMask;
    end
    else if Kind = 'paste_mask_expansion' then
    begin
        PMask := PCBServer.PCBRuleFactory(eRule_PasteMaskExpansion);
        PMask.Expansion := RuleValue(Values, 'expansion', 0);
        Rule := PMask;
    end
    else if Kind = 'polygon_connect' then
    begin
        Connect := PCBServer.PCBRuleFactory(eRule_PolygonConnectStyle);
        Style := Values.Values['connect_style'];
        if Style = 'direct' then
            Connect.ConnectStyle := eDirectConnectToPlane
        else if Style = 'none' then
            Connect.ConnectStyle := eNoConnect
        else
            Connect.ConnectStyle := eReliefConnectToPlane;
        if RuleHasValue(Values, 'conductor_width') then
            Connect.ReliefConductorWidth := RuleValue(Values, 'conductor_width', 0);
        if RuleHasValue(Values, 'air_gap') then
            Connect.ReliefAirGap := RuleValue(Values, 'air_gap', 0);
        if RuleHasValue(Values, 'entries') then
            Connect.ReliefEntries := RuleValue(Values, 'entries', 4);
        Rule := Connect;
    end;
    if Rule = nil then
    begin
        Result := 'ERROR: Unknown rule kind: ' + Kind;
        Exit;
    end;

    Rule.Name := Name;
    Rule.Scope1Expression := Scope1;
    Rule.Scope2Expression := Scope2;
    if Comment <> '' then Rule.Comment := Comment;

    // PostProcess must run whatever happens, or Altium's undo stays broken
    PCBServer.PreProcess;
    try
        if Existing <> nil then
        begin
            Board.RemovePCBObject(Existing);
            PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Existing.I_ObjectAddress);
        end;
        Board.AddPCBObject(Rule);
        PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Rule.I_ObjectAddress);
    finally
        PCBServer.PostProcess;
    end;

    Props := TStringList.Create;
    try
        AddJSONBoolean(Props, 'success', True);
        AddJSONProperty(Props, 'name', Rule.Name);
        AddJSONProperty(Props, 'descriptor', Rule.Descriptor);
        AddJSONProperty(Props, 'scope1', Rule.Scope1Expression);
        AddJSONProperty(Props, 'scope2', Rule.Scope2Expression);
        // A rule added by script always becomes priority 1 of its kind, and
        // Priority cannot be set from a script
        AddJSONInteger(Props, 'priority', Rule.Priority);
        AddJSONInteger(Props, 'other_rules_of_kind', OtherRulesOfKind(Board, Rule));
        AddJSONBoolean(Props, 'enabled', Rule.Enabled);
        AddJSONBoolean(Props, 'replaced', Existing <> nil);
        AddJSONProperty(Props, 'board', Board.FileName);
        Result := BuildJSONObject(Props);
    finally
        Props.Free;
    end;
end;

// Function to get all PCB rules
function GetPCBRules(ROOT_DIR: String): String;
Var
    Board         : IPCB_Board;
    Rule          : IPCB_Rule;
    BoardIterator : IPCB_BoardIterator;
    RulesArray    : TStringList;
    RuleProps     : TStringList;
    OutputLines   : TStringList;
begin
    // Retrieve the current board
    Board := GetBoardSafe(0);
    if (Board = Nil) then
    begin
        Result := '[]';
        Exit;
    end;

    // Create array for rules
    RulesArray := TStringList.Create;
    
    try
        // Retrieve the iterator
        BoardIterator := Board.BoardIterator_Create;
        BoardIterator.AddFilter_ObjectSet(MkSet(eRuleObject));
        BoardIterator.AddFilter_LayerSet(AllLayers);
        BoardIterator.AddFilter_Method(eProcessAll);

        // Process each rule
        Rule := BoardIterator.FirstPCBObject;
        while (Rule <> Nil) do
        begin
            // Create rule properties
            RuleProps := TStringList.Create;
            try
                // Add rule descriptor
                AddJSONProperty(RuleProps, 'name', Rule.Name);
                AddJSONBoolean(RuleProps, 'enabled', Rule.Enabled);
                AddJSONInteger(RuleProps, 'priority', Rule.Priority);
                AddJSONProperty(RuleProps, 'descriptor', Rule.Descriptor);
                AddJSONProperty(RuleProps, 'rule_kind', Rule.GetState_ShortDescriptorString);
                AddJSONProperty(RuleProps, 'filter1', Rule.Scope1Expression);
                AddJSONProperty(RuleProps, 'filter2', Rule.Scope2Expression);

                // Add to rules array
                RulesArray.Add(BuildJSONObject(RuleProps, 1));
            finally
                RuleProps.Free;
            end;
            
            // Move to next rule
            Rule := BoardIterator.NextPCBObject;
        end;

        // Clean up the iterator
        Board.BoardIterator_Destroy(BoardIterator);
        
        // Build the final JSON array
        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONArray(RulesArray);
            Result := WriteJSONToFile(OutputLines, ROOT_DIR+'\temp_rules_data.json');
        finally
            OutputLines.Free;
        end;
    finally
        RulesArray.Free;
    end;
end;

// One primitive of a violation: what it is, its net, and where
function ViolationPrimitiveJSON(Board: IPCB_Board; Prim: IPCB_Primitive): String;
var
    Props : TStringList;
    Rect  : TCoordRect;
    Detail, NetName : String;
begin
    Props := TStringList.Create;
    try
        Detail := '';
        NetName := '';
        try Detail := Prim.Detail; except end;
        try if Prim.Net <> nil then NetName := Prim.Net.Name; except end;
        AddJSONProperty(Props, 'object', Detail);
        AddJSONProperty(Props, 'net', NetName);
        try AddJSONProperty(Props, 'layer', Layer2String(Prim.Layer)); except end;
        try
            Rect := Prim.BoundingRectangle;
            AddJSONNumber(Props, 'x_mils', CoordToMils((Rect.Left + Rect.Right) div 2 - Board.XOrigin));
            AddJSONNumber(Props, 'y_mils', CoordToMils((Rect.Bottom + Rect.Top) div 2 - Board.YOrigin));
        except
        end;
        Result := BuildJSONObject(Props, 2);
    finally
        Props.Free;
    end;
end;

// Run the design rule check on the focused board and list the violations it
// leaves on the board. PCB:DesignRuleCheck opens the modal Design Rule
// Checker dialog and returns once it closes; run_drc presses its Run button
// from outside Altium. Coordinates are mils relative to the board origin.
// The enabled rules go along, so run_drc can tell which ones the check
// skipped. Restore brings the board back to the front afterwards: Altium
// focuses the report it opens, and GetCurrentPCBBoard is then nil.
function RunDRC(MaxViolations: Integer; Restore: Boolean): String;
var
    Board     : IPCB_Board;
    Iterator  : IPCB_BoardIterator;
    Violation : IPCB_Violation;
    Rule      : IPCB_Rule;
    BoardDoc  : IServerDocument;
    Rect      : TCoordRect;
    Items, Rules, Props, ResultProps : TStringList;
    Count     : Integer;
    RuleName  : String;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;

    Rules := TStringList.Create;
    Iterator := Board.BoardIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eRuleObject));
    Iterator.AddFilter_LayerSet(AllLayers);
    Iterator.AddFilter_Method(eProcessAll);
    Rule := Iterator.FirstPCBObject;
    while Rule <> nil do
    begin
        if Rule.Enabled then
        begin
            Props := TStringList.Create;
            try
                AddJSONProperty(Props, 'name', Rule.Name);
                AddJSONInteger(Props, 'kind', Rule.RuleKind);
                AddJSONProperty(Props, 'kind_name', Rule.GetState_ShortDescriptorString);
                AddJSONProperty(Props, 'descriptor', Rule.Descriptor);
                AddJSONProperty(Props, 'filter1', Rule.Scope1Expression);
                AddJSONProperty(Props, 'filter2', Rule.Scope2Expression);
                Rules.Add(BuildJSONObject(Props, 1));
            finally
                Props.Free;
            end;
        end;
        Rule := Iterator.NextPCBObject;
    end;
    Board.BoardIterator_Destroy(Iterator);

    ResetParameters;
    RunProcess('PCB:DesignRuleCheck');

    if Restore then
    begin
        BoardDoc := Client.GetDocumentByPath(Board.FileName);
        if BoardDoc <> nil then Client.ShowDocument(BoardDoc);
    end;

    Items := TStringList.Create;
    ResultProps := TStringList.Create;
    try
        Count := 0;
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eViolationObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Violation := Iterator.FirstPCBObject;
        while Violation <> nil do
        begin
            Count := Count + 1;
            if Count <= MaxViolations then
            begin
                Props := TStringList.Create;
                try
                    RuleName := '';
                    try if Violation.Rule <> nil then RuleName := Violation.Rule.Name; except end;
                    AddJSONProperty(Props, 'rule', RuleName);
                    // Description and the violation's own layer are empty;
                    // Descriptor says what is wrong and by how much
                    try AddJSONProperty(Props, 'description', Violation.Descriptor); except end;
                    try
                        Rect := Violation.BoundingRectangle;
                        AddJSONNumber(Props, 'x_mils', CoordToMils((Rect.Left + Rect.Right) div 2 - Board.XOrigin));
                        AddJSONNumber(Props, 'y_mils', CoordToMils((Rect.Bottom + Rect.Top) div 2 - Board.YOrigin));
                    except
                    end;
                    try
                        if Violation.Primitive1 <> nil then
                            Props.Add('"primitive1": ' + ViolationPrimitiveJSON(Board, Violation.Primitive1));
                    except
                    end;
                    try
                        if Violation.Primitive2 <> nil then
                            Props.Add('"primitive2": ' + ViolationPrimitiveJSON(Board, Violation.Primitive2));
                    except
                    end;
                    Items.Add(BuildJSONObject(Props, 1));
                finally
                    Props.Free;
                end;
            end;
            Violation := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);

        AddJSONBoolean(ResultProps, 'success', True);
        AddJSONProperty(ResultProps, 'board', Board.FileName);
        AddJSONInteger(ResultProps, 'violation_count', Count);
        ResultProps.Add(BuildJSONArray(Items, 'violations'));
        ResultProps.Add(BuildJSONArray(Rules, 'enabled_rules'));
        Result := BuildJSONObject(ResultProps);
    finally
        Items.Free;
        Rules.Free;
        ResultProps.Free;
    end;
end;

// Function to get all component data from the PCB
function GetAllComponentData(ROOT_DIR: String, SelectedOnly: Boolean = False): String;
var
    Board       : IPCB_Board;
    Iterator    : IPCB_BoardIterator;
    Component   : IPCB_Component;
    ComponentsArray : TStringList;
    ComponentProps : TStringList;
    Rect        : TCoordRect;
    xorigin, yorigin : Integer;
    i           : Integer;
    ComponentCount : Integer;
    OutputLines : TStringList;
begin
    // Retrieve the current board
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := '[]';
        Exit;
    end;
    
    // Get board origin coordinates
    xorigin := Board.XOrigin;
    yorigin := Board.YOrigin;

    // Create array for components
    ComponentsArray := TStringList.Create;
    
    try
        // Create an iterator to find all components
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eComponentObject));
        Iterator.AddFilter_IPCB_LayerSet(LayerSet.AllLayers);
        Iterator.AddFilter_Method(eProcessAll);

        // Process each component
        Component := Iterator.FirstPCBObject;
        while (Component <> Nil) do
        begin
            // Process either all components or only selected ones
            if ((not SelectedOnly) or (SelectedOnly and Component.Selected)) then
            begin
                // Create component properties
                ComponentProps := TStringList.Create;
                try
                    // Get bounds
                    Rect := Component.BoundingRectangleNoNameComment;
                    
                    // Add properties
                    AddJSONProperty(ComponentProps, 'designator', Component.Name.Text);
                    AddJSONProperty(ComponentProps, 'name', Component.Identifier);
                    AddJSONProperty(ComponentProps, 'description', Component.SourceDescription);
                    AddJSONProperty(ComponentProps, 'footprint', Component.Pattern);
                    AddJSONProperty(ComponentProps, 'layer', Layer2String(Component.Layer));
                    AddJSONNumber(ComponentProps, 'x', CoordToMils(Component.x - xorigin));
                    AddJSONNumber(ComponentProps, 'y', CoordToMils(Component.y - yorigin));
                    AddJSONNumber(ComponentProps, 'width', CoordToMils(Rect.Right - Rect.Left));
                    AddJSONNumber(ComponentProps, 'height', CoordToMils(Rect.Top - Rect.Bottom));
                    AddJSONNumber(ComponentProps, 'rotation', Component.Rotation);

                    // Add to components array
                    ComponentsArray.Add(BuildJSONObject(ComponentProps, 1));
                finally
                    ComponentProps.Free;
                end;
            end;
            
            // Move to next component
            Component := Iterator.NextPCBObject;
        end;

        // Clean up the iterator
        Board.BoardIterator_Destroy(Iterator);
        
        // Build the final JSON array
        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONArray(ComponentsArray);
            Result := WriteJSONToFile(OutputLines, ROOT_DIR+'\temp_component_data.json');
        finally
            OutputLines.Free;
        end;
    finally
        ComponentsArray.Free;
    end;
end;

// Example refactored function using the new JSON utilities
function GetSelectedComponentsCoordinates(ROOT_DIR: String): String;
var
    Board       : IPCB_Board;
    Component   : IPCB_Component;
    Rect        : TCoordRect;
    xorigin, yorigin : Integer;
    ComponentsArray : TStringList;
    ComponentProps : TStringList;
    OutputLines : TStringList;
    i : Integer;
begin
    Result := '';

    // Retrieve the current board
    Board := GetBoardSafe(0);
    if Board = nil then Exit;

    // Get board origin coordinates
    xorigin := Board.XOrigin;
    yorigin := Board.YOrigin;

    // Create output and components array
    OutputLines := TStringList.Create;
    ComponentsArray := TStringList.Create;
    
    try
        // Process each selected component
        for i := 0 to Board.SelectecObjectCount - 1 do
        begin
            // Only process selected components
            if Board.SelectecObject[i].ObjectId = eComponentObject then
            begin
                // Cast to component type
                Component := Board.SelectecObject[i];
                
                // Get component bounds
                Rect := Component.BoundingRectangleNoNameComment;
                
                // Create component properties
                ComponentProps := TStringList.Create;
                try
                    // Add component properties
                    AddJSONProperty(ComponentProps, 'designator', Component.Name.Text);
                    AddJSONProperty(ComponentProps, 'layer', Layer2String(Component.Layer));
                    AddJSONProperty(ComponentProps, 'footprint', Component.Pattern);
                    AddJSONNumber(ComponentProps, 'x', CoordToMils(Component.x - xorigin));
                    AddJSONNumber(ComponentProps, 'y', CoordToMils(Component.y - yorigin));
                    AddJSONNumber(ComponentProps, 'width', CoordToMils(Rect.Right - Rect.Left));
                    AddJSONNumber(ComponentProps, 'height', CoordToMils(Rect.Top - Rect.Bottom));
                    AddJSONNumber(ComponentProps, 'rotation', Component.Rotation);
                    
                    // Add component JSON to array
                    ComponentsArray.Add(BuildJSONObject(ComponentProps, 1));
                finally
                    ComponentProps.Free;
                end;
            end;
        end;
        
        // If components found, build array
        if ComponentsArray.Count > 0 then
            Result := BuildJSONArray(ComponentsArray)
        else
            Result := '[]';
            
        // For consistency with existing code, write to file and read back
        OutputLines.Text := Result;
        Result := WriteJSONToFile(OutputLines, ROOT_DIR+'\temp_selected_components.json');
    finally
        ComponentsArray.Free;
        OutputLines.Free;
    end;
end;

// Function to get pin data for specified components
function GetComponentPinsFromList(ROOT_DIR: String; DesignatorsList: TStringList): String;
var
    Board           : IPCB_Board;
    Component       : IPCB_Component;
    ComponentsArray : TStringList;
    CompProps       : TStringList;
    PinsArray       : TStringList;
    GrpIter         : IPCB_GroupIterator;
    Pad             : IPCB_Pad;
    NetName         : String;
    xorigin, yorigin : Integer;
    PinProps        : TStringList;
    PinCount, PinsProcessed : Integer;
    Designator      : String;
    i               : Integer;
    OutputLines     : TStringList;
    CompX, CompY    : Double;
    CompRad         : Double;
    AbsDX, AbsDY    : Double;
    RelDX, RelDY    : Double;
begin
    // Retrieve the current board
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := '[]';
        Exit;
    end;
    
    // Get board origin coordinates
    xorigin := Board.XOrigin;
    yorigin := Board.YOrigin;

    // Create array for components
    ComponentsArray := TStringList.Create;
    
    try
        // Process each designator
        for i := 0 to DesignatorsList.Count - 1 do
        begin
            Designator := Trim(DesignatorsList[i]);
            
            // Use direct function to get component by designator
            Component := Board.GetPcbComponentByRefDes(Designator);
            
            if (Component <> Nil) then
            begin
                // Create component properties
                CompProps := TStringList.Create;
                PinsArray := TStringList.Create;
                
                try
                    // Add designator to component
                    AddJSONProperty(CompProps, 'designator', Component.Name.Text);

                    // Component placement info so pin data is self-contained
                    CompX := CoordToMils(Component.x - xorigin);
                    CompY := CoordToMils(Component.y - yorigin);
                    CompRad := Component.Rotation * Pi / 180;
                    AddJSONNumber(CompProps, 'x', CompX);
                    AddJSONNumber(CompProps, 'y', CompY);
                    AddJSONNumber(CompProps, 'rotation', Component.Rotation);
                    AddJSONProperty(CompProps, 'layer', Layer2String(Component.Layer));

                    // Create pad iterator
                    GrpIter := Component.GroupIterator_Create;
                    GrpIter.SetState_FilterAll;
                    GrpIter.AddFilter_ObjectSet(MkSet(ePadObject));
                    
                    // Count pins
                    PinCount := 0;
                    Pad := GrpIter.FirstPCBObject;
                    while (Pad <> Nil) do
                    begin
                        if Pad.InComponent then
                            PinCount := PinCount + 1;
                        Pad := GrpIter.NextPCBObject;
                    end;
                    
                    // Reset iterator
                    Component.GroupIterator_Destroy(GrpIter);
                    GrpIter := Component.GroupIterator_Create;
                    GrpIter.SetState_FilterAll;
                    GrpIter.AddFilter_ObjectSet(MkSet(ePadObject));
                    
                    // Process each pad
                    PinsProcessed := 0;
                    Pad := GrpIter.FirstPCBObject;
                    while (Pad <> Nil) do
                    begin
                        if Pad.InComponent then
                        begin
                            // Get net name if connected
                            if (Pad.Net <> Nil) then
                                NetName := Pad.Net.Name
                            else
                                NetName := '';
                                
                            // Create pin properties
                            PinProps := TStringList.Create;
                            try
                                AddJSONProperty(PinProps, 'name', Pad.Name);
                                AddJSONProperty(PinProps, 'net', NetName);
                                AddJSONNumber(PinProps, 'x', CoordToMils(Pad.x - xorigin));
                                AddJSONNumber(PinProps, 'y', CoordToMils(Pad.y - yorigin));

                                // Pad offset from the component origin in the
                                // footprint's rotation-0 frame: un-rotate the
                                // current offset, and un-mirror X for parts on
                                // the bottom side. Predicted pad position after
                                // placement = origin + (mirror-x if bottom,
                                // then rotate CCW by rotation) applied to dx/dy.
                                AbsDX := CoordToMils(Pad.x - xorigin) - CompX;
                                AbsDY := CoordToMils(Pad.y - yorigin) - CompY;
                                RelDX := AbsDX * Cos(CompRad) + AbsDY * Sin(CompRad);
                                RelDY := -AbsDX * Sin(CompRad) + AbsDY * Cos(CompRad);
                                if (Component.Layer = eBottomLayer) then
                                begin
                                    RelDX := -(AbsDX * Cos(CompRad) - AbsDY * Sin(CompRad));
                                    RelDY := AbsDX * Sin(CompRad) + AbsDY * Cos(CompRad);
                                end;
                                // Round away trig noise (0.0001 mil resolution)
                                RelDX := Round(RelDX * 10000) / 10000;
                                RelDY := Round(RelDY * 10000) / 10000;
                                AddJSONNumber(PinProps, 'dx', RelDX);
                                AddJSONNumber(PinProps, 'dy', RelDY);

                                AddJSONNumber(PinProps, 'rotation', Pad.Rotation);
                                AddJSONProperty(PinProps, 'layer', Layer2String(Pad.Layer));
                                AddJSONNumber(PinProps, 'width', CoordToMils(Pad.XSizeOnLayer[Pad.Layer]));
                                AddJSONNumber(PinProps, 'height', CoordToMils(Pad.YSizeOnLayer[Pad.Layer]));
                                AddJSONProperty(PinProps, 'shape', ShapeToString(Pad.ShapeOnLayer[Pad.Layer]));
                                
                                // Add to pins array
                                PinsArray.Add(BuildJSONObject(PinProps, 3));
                                
                                // Increment counter
                                PinsProcessed := PinsProcessed + 1;
                            finally
                                PinProps.Free;
                            end;
                        end;
                        
                        Pad := GrpIter.NextPCBObject;
                    end;
                    
                    // Clean up iterator
                    Component.GroupIterator_Destroy(GrpIter);
                    
                    // Add pins array to component
                    CompProps.Add(BuildJSONArray(PinsArray, 'pins', 1));
                    
                    // Add to components array
                    ComponentsArray.Add(BuildJSONObject(CompProps, 1));
                finally
                    CompProps.Free;
                    PinsArray.Free;
                end;
            end
            else
            begin
                // Component not found, add empty component
                CompProps := TStringList.Create;
                try
                    AddJSONProperty(CompProps, 'designator', Designator);
                    CompProps.Add('"pins": []');
                    
                    // Add to components array
                    ComponentsArray.Add(BuildJSONObject(CompProps, 1));
                finally
                    CompProps.Free;
                end;
            end;
        end;
        
        // Build the final JSON array
        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONArray(ComponentsArray);
            Result := WriteJSONToFile(OutputLines, ROOT_DIR+'\temp_pins_data.json');
        finally
            OutputLines.Free;
        end;
    finally
        ComponentsArray.Free;
    end;
end;

// Set absolute position of a single component
function SetComponentPosition(Designator: String; NewX, NewY: Float; Rotation: Float): String;
var
    Board: IPCB_Board;
    Component: IPCB_Component;
    ResultProps: TStringList;
    xorigin, yorigin: TCoord;
begin
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := '{"success": false, "error": "No PCB document is currently active"}';
        Exit;
    end;
    
    Component := Board.GetPcbComponentByRefDes(Designator);
    if (Component = nil) then
    begin
        Result := '{"success": false, "error": "Component not found: ' + Designator + '"}';
        Exit;
    end;
    
    // Get board origin
    xorigin := Board.XOrigin;
    yorigin := Board.YOrigin;
    
    ResultProps := TStringList.Create;
    try
        PCBServer.PreProcess;
        PCBServer.SendMessageToRobots(Component.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);
        
        // Set absolute position using MoveToXY
        // Add origin back since input coordinates are relative to origin
        Component.MoveToXY(MilsToCoord(NewX) + xorigin, MilsToCoord(NewY) + yorigin);
        
        // Set rotation if specified (use -1 to keep current)
        if (Rotation >= 0) then
            Component.Rotation := Rotation;
        
        PCBServer.SendMessageToRobots(Component.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);
        PCBServer.PostProcess;
        
        Client.SendMessage('PCB:Zoom', 'Action=Redraw', 255, Client.CurrentView);
        
        AddJSONProperty(ResultProps, 'designator', Designator);
        // AddJSONNumber: FloatToStr writes the locale's decimal separator,
        // and a decimal comma made the reply invalid JSON (#31)
        AddJSONNumber(ResultProps, 'new_x', NewX);
        AddJSONNumber(ResultProps, 'new_y', NewY);
        AddJSONNumber(ResultProps, 'rotation', Component.Rotation);
        
        Result := '{"success": true, "result": ' + BuildJSONObject(ResultProps) + '}';
    finally
        ResultProps.Free;
    end;
end;

// Create a PCB footprint (SMD pads + silkscreen + courtyard) in the active PcbLib
function CreatePCBFootprint(FootprintName: String; Description: String; PadsList: TStringList; CourtyardXMM: Double; CourtyardYMM: Double): String;
var
    PcbLib      : IPCB_Library;
    LibComp     : IPCB_Component;
    Pad         : IPCB_Pad;
    Track       : IPCB_Track;
    ResultProps : TStringList;
    OutputLines : TStringList;
    i, j        : Integer;
    PadData     : String;
    PadNum      : String;
    XMM, YMM    : Double;
    WMM, HMM    : Double;
    ShapeStr    : String;
    PadShape    : TShape;
    PadCount    : Integer;
    MaxX, MaxY  : Double;
    MinX, MinY  : Double;
    CrtX1, CrtY1, CrtX2, CrtY2 : Double;
    TrackWidth  : TCoord;
    FieldStart  : Integer;
    Fields      : TStringList;
    SilkLayer   : TLayer;
begin
    PcbLib := GetPcbLibSafe(0);
    if PcbLib = nil then
    begin
        Result := '{"success": false, "error": "No PCB library document is currently active. Open a .PcbLib file first."}';
        Exit;
    end;

    ResultProps := TStringList.Create;
    Fields := TStringList.Create;
    PadCount := 0;
    MaxX := -1e9; MaxY := -1e9;
    MinX :=  1e9; MinY :=  1e9;
    SilkLayer := String2Layer('Top Overlay');

    try
        // One undo step; this is also what marks the library as modified
        PCBServer.PreProcess;
        LibComp := PCBServer.CreatePCBLibComp;
        LibComp.Name := FootprintName;
        LibComp.Description := Description;

        PcbLib.RegisterComponent(LibComp);

        for i := 0 to PadsList.Count - 1 do
        begin
            PadData := Trim(PadsList[i]);
            if (PadData = '') then continue;

            // Parse pipe-delimited fields manually
            Fields.Clear;
            FieldStart := 1;
            for j := 1 to Length(PadData) + 1 do
            begin
                if (j > Length(PadData)) or (PadData[j] = '|') then
                begin
                    Fields.Add(Trim(Copy(PadData, FieldStart, j - FieldStart)));
                    FieldStart := j + 1;
                end;
            end;

            if Fields.Count < 5 then continue;

            PadNum := Fields[0];
            XMM := SafeStrToFloat(Fields[1]);
            YMM := SafeStrToFloat(Fields[2]);
            WMM := SafeStrToFloat(Fields[3]);
            HMM := SafeStrToFloat(Fields[4]);

            if Fields.Count >= 6 then
                ShapeStr := Fields[5]
            else
                ShapeStr := 'Rect';

            if ShapeStr = 'Round' then
                PadShape := eRounded
            else if ShapeStr = 'Oval' then
                PadShape := eRoundedRectangle
            else
                PadShape := eRectangular;

            Pad := PCBServer.PCBObjectFactory(ePadObject, eNoDimension, eCreate_Default);
            Pad.Name := PadNum;
            Pad.Mode := ePadMode_Simple;
            Pad.HoleSize := 0;
            Pad.x := MMsToCoord(XMM);
            Pad.y := MMsToCoord(YMM);
            Pad.Layer := eTopLayer;
            Pad.TopXSize := MMsToCoord(WMM);
            Pad.TopYSize := MMsToCoord(HMM);
            Pad.TopShape := PadShape;
            // Every pad the tool creates is locked
            Pad.Moveable := False;

            LibComp.AddPCBObject(Pad);

            if (XMM - WMM/2) < MinX then MinX := XMM - WMM/2;
            if (YMM - HMM/2) < MinY then MinY := YMM - HMM/2;
            if (XMM + WMM/2) > MaxX then MaxX := XMM + WMM/2;
            if (YMM + HMM/2) > MaxY then MaxY := YMM + HMM/2;

            PadCount := PadCount + 1;
        end;

        // Compute courtyard extents
        if (CourtyardXMM > 0) and (CourtyardYMM > 0) then
        begin
            CrtX1 := -CourtyardXMM; CrtX2 :=  CourtyardXMM;
            CrtY1 := -CourtyardYMM; CrtY2 :=  CourtyardYMM;
        end
        else
        begin
            CrtX1 := MinX - 0.25; CrtX2 := MaxX + 0.25;
            CrtY1 := MinY - 0.25; CrtY2 := MaxY + 0.25;
        end;

        TrackWidth := MMsToCoord(0.1);

        // Courtyard on Mechanical 15
        Track := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
        Track.Layer := ILayer.MechanicalLayer(15);
        Track.x1 := MMsToCoord(CrtX1); Track.y1 := MMsToCoord(CrtY1);
        Track.x2 := MMsToCoord(CrtX2); Track.y2 := MMsToCoord(CrtY1);
        Track.Width := TrackWidth;
        LibComp.AddPCBObject(Track);

        Track := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
        Track.Layer := ILayer.MechanicalLayer(15);
        Track.x1 := MMsToCoord(CrtX1); Track.y1 := MMsToCoord(CrtY2);
        Track.x2 := MMsToCoord(CrtX2); Track.y2 := MMsToCoord(CrtY2);
        Track.Width := TrackWidth;
        LibComp.AddPCBObject(Track);

        Track := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
        Track.Layer := ILayer.MechanicalLayer(15);
        Track.x1 := MMsToCoord(CrtX1); Track.y1 := MMsToCoord(CrtY1);
        Track.x2 := MMsToCoord(CrtX1); Track.y2 := MMsToCoord(CrtY2);
        Track.Width := TrackWidth;
        LibComp.AddPCBObject(Track);

        Track := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
        Track.Layer := ILayer.MechanicalLayer(15);
        Track.x1 := MMsToCoord(CrtX2); Track.y1 := MMsToCoord(CrtY1);
        Track.x2 := MMsToCoord(CrtX2); Track.y2 := MMsToCoord(CrtY2);
        Track.Width := TrackWidth;
        LibComp.AddPCBObject(Track);

        // Silkscreen on TopOverlay (inset 0.1mm from courtyard)
        Track := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
        Track.Layer := SilkLayer;
        Track.x1 := MMsToCoord(CrtX1+0.1); Track.y1 := MMsToCoord(CrtY1+0.1);
        Track.x2 := MMsToCoord(CrtX2-0.1); Track.y2 := MMsToCoord(CrtY1+0.1);
        Track.Width := TrackWidth;
        LibComp.AddPCBObject(Track);

        Track := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
        Track.Layer := SilkLayer;
        Track.x1 := MMsToCoord(CrtX1+0.1); Track.y1 := MMsToCoord(CrtY2-0.1);
        Track.x2 := MMsToCoord(CrtX2-0.1); Track.y2 := MMsToCoord(CrtY2-0.1);
        Track.Width := TrackWidth;
        LibComp.AddPCBObject(Track);

        // Left silk — split to mark pin 1 (gap at top-left corner for pin 1 indicator)
        Track := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
        Track.Layer := SilkLayer;
        Track.x1 := MMsToCoord(CrtX1+0.1); Track.y1 := MMsToCoord(CrtY1+0.1);
        Track.x2 := MMsToCoord(CrtX1+0.1); Track.y2 := MMsToCoord(CrtY2-0.6);
        Track.Width := TrackWidth;
        LibComp.AddPCBObject(Track);

        // Right silk
        Track := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
        Track.Layer := SilkLayer;
        Track.x1 := MMsToCoord(CrtX2-0.1); Track.y1 := MMsToCoord(CrtY1+0.1);
        Track.x2 := MMsToCoord(CrtX2-0.1); Track.y2 := MMsToCoord(CrtY2-0.1);
        Track.Width := TrackWidth;
        LibComp.AddPCBObject(Track);

        // Register with library board, navigate, and refresh
        PCBServer.PostProcess;
        PcbLib.CurrentComponent := LibComp;
        PcbLib.Board.ViewManager_FullUpdate;
        MarkDocumentModified(PcbLib.Board.FileName);

        AddJSONBoolean(ResultProps, 'success', True);
        AddJSONProperty(ResultProps, 'footprint_name', FootprintName);
        AddJSONInteger(ResultProps, 'pad_count', PadCount);
        AddJSONNumber(ResultProps, 'courtyard_width_mm', CrtX2 - CrtX1);
        AddJSONNumber(ResultProps, 'courtyard_height_mm', CrtY2 - CrtY1);

        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONObject(ResultProps);
            Result := OutputLines.Text;
        finally
            OutputLines.Free;
        end;
    finally
        ResultProps.Free;
        Fields.Free;
    end;
end;

// Function to move components by X and Y offsets and set rotation
function MoveComponentsByDesignators(DesignatorsList: TStringList; XOffset, YOffset: TCoord; Rotation: TAngle): String;
var
    Board          : IPCB_Board;
    Component      : IPCB_Component;
    ResultProps    : TStringList;
    MissingArray   : TStringList;
    Designator     : String;
    i              : Integer;
    MovedCount     : Integer;
    OutputLines    : TStringList;
begin
    // Retrieve the current board
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := 'ERROR: No PCB document is currently active';
        Exit;
    end;
    
    // Create output properties
    ResultProps := TStringList.Create;
    MissingArray := TStringList.Create;
    MovedCount := 0;
    
    try
        // Start transaction
        PCBServer.PreProcess;
        
        // Process each designator
        for i := 0 to DesignatorsList.Count - 1 do
        begin
            Designator := Trim(DesignatorsList[i]);
            
            // Use direct function to get component by designator
            Component := Board.GetPcbComponentByRefDes(Designator);
            
            if (Component <> Nil) then
            begin
                // Begin modify
                PCBServer.SendMessageToRobots(Component.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);
                
                // Move the component by the specified offsets
                Component.MoveByXY(XOffset, YOffset);
                
                // Set rotation if specified (non-zero)
                if (Rotation <> 0) then
                    Component.Rotation := Rotation;
                
                // End modify
                PCBServer.SendMessageToRobots(Component.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);
                
                MovedCount := MovedCount + 1;
            end
            else
            begin
                // Add to missing designators list
                MissingArray.Add('"' + JSONEscapeString(Designator) + '"');
            end;
        end;
        
        // End transaction
        PCBServer.PostProcess;
        
        // Update PCB document
        Client.SendMessage('PCB:Zoom', 'Action=Redraw', 255, Client.CurrentView);
        
        // Create result JSON
        AddJSONInteger(ResultProps, 'moved_count', MovedCount);
        
        // Add missing designators array
        if (MissingArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(MissingArray, 'missing_designators'))
        else
            ResultProps.Add('"missing_designators": []');
        
        // Build final JSON
        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONObject(ResultProps);
            Result := OutputLines.Text;
        finally
            OutputLines.Free;
        end;
    finally
        ResultProps.Free;
        MissingArray.Free;
    end;
end;

// Minimum primitive-to-primitive distance between two components in mils,
// ignoring text primitives (designator/comment strings float over neighbors
// and would poison the measurement). 0 = touching or overlapping.
function ComponentMinDistance(Board: IPCB_Board; CompA, CompB: IPCB_Component): Double;
var
    ItA, ItB : IPCB_GroupIterator;
    PA, PB   : IPCB_Primitive;
    D, MinD  : Integer;
begin
    MinD := 2147483647;

    ItA := CompA.GroupIterator_Create;
    ItA.SetState_FilterAll;
    PA := ItA.FirstPCBObject;
    while (PA <> nil) do
    begin
        if (PA.ObjectId <> eTextObject) then
        begin
            ItB := CompB.GroupIterator_Create;
            ItB.SetState_FilterAll;
            PB := ItB.FirstPCBObject;
            while (PB <> nil) do
            begin
                if (PB.ObjectId <> eTextObject) then
                begin
                    D := Board.PrimPrimDistance(PA, PB);
                    if (D < MinD) then MinD := D;
                end;

                // Early exit once touching - it cannot get closer
                if (MinD = 0) then
                    PB := nil
                else
                    PB := ItB.NextPCBObject;
            end;
            CompB.GroupIterator_Destroy(ItB);
        end;

        if (MinD = 0) then
            PA := nil
        else
            PA := ItA.NextPCBObject;
    end;
    CompA.GroupIterator_Destroy(ItA);

    Result := CoordToMils(MinD);
end;

// Check component placement for overlaps and clearance violations.
// Targets are the given designators (or the current selection when the list
// is empty); each target is checked against every other component on the same
// side of the board. Bounding boxes act as a fast prefilter; close pairs are
// measured precisely with Board.PrimPrimDistance (minimum distance between
// any two primitives of the components, 0 = touching/overlapping).
function CheckPlacement(DesignatorsList: TStringList; ClearanceMils: Double): String;
var
    Board           : IPCB_Board;
    Iterator        : IPCB_BoardIterator;
    Target, Other   : IPCB_Component;
    Targets         : TStringList;
    Processed       : TStringList;
    MissingArray    : TStringList;
    ViolationsArray : TStringList;
    VProps          : TStringList;
    ResultProps     : TStringList;
    RectA, RectB    : TCoordRect;
    Designator      : String;
    i               : Integer;
    OverlapX, OverlapY : Double;
    Separation      : Double;
    DistMils        : Double;
    PairsChecked    : Integer;
    IsOverlap       : Boolean;
begin
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := 'ERROR: No PCB document is currently active';
        Exit;
    end;

    if (ClearanceMils <= 0) then
        ClearanceMils := 6;

    Targets := TStringList.Create;
    Processed := TStringList.Create;
    MissingArray := TStringList.Create;
    ViolationsArray := TStringList.Create;
    ResultProps := TStringList.Create;
    PairsChecked := 0;

    try
        // Build the target list: explicit designators, or current selection
        if (DesignatorsList.Count > 0) then
        begin
            for i := 0 to DesignatorsList.Count - 1 do
            begin
                Designator := Trim(DesignatorsList[i]);
                if (Board.GetPcbComponentByRefDes(Designator) <> nil) then
                    Targets.Add(Designator)
                else
                    MissingArray.Add('"' + JSONEscapeString(Designator) + '"');
            end;
        end
        else
        begin
            for i := 0 to Board.SelectecObjectCount - 1 do
                if (Board.SelectecObject[i].ObjectId = eComponentObject) then
                    Targets.Add(Board.SelectecObject[i].Name.Text);
        end;

        if (Targets.Count = 0) then
        begin
            if (DesignatorsList.Count > 0) then
                Result := 'ERROR: None of the given designators is on ' + ExtractFileName(Board.FileName) +
                          ': ' + DesignatorsList.CommaText
            else
                Result := 'ERROR: No components to check (no designators given and no components selected)';
            Exit;
        end;

        // Check each target against every other component on the same side
        for i := 0 to Targets.Count - 1 do
        begin
            Target := Board.GetPcbComponentByRefDes(Targets[i]);
            RectA := Target.BoundingRectangleNoNameComment;

            Iterator := Board.BoardIterator_Create;
            Iterator.AddFilter_ObjectSet(MkSet(eComponentObject));
            Iterator.AddFilter_IPCB_LayerSet(LayerSet.AllLayers);
            Iterator.AddFilter_Method(eProcessAll);

            Other := Iterator.FirstPCBObject;
            while (Other <> nil) do
            begin
                if (Other.Name.Text <> Target.Name.Text) and
                   (Other.Layer = Target.Layer) and
                   (Processed.IndexOf(Other.Name.Text) < 0) then
                begin
                    RectB := Other.BoundingRectangleNoNameComment;

                    // Bounding-box overlap/separation in mils (negative = gap)
                    OverlapX := CoordToMils(Min(RectA.Right, RectB.Right) - Max(RectA.Left, RectB.Left));
                    OverlapY := CoordToMils(Min(RectA.Top, RectB.Top) - Max(RectA.Bottom, RectB.Bottom));

                    if (OverlapX > 0) and (OverlapY > 0) then
                        Separation := 0
                    else
                        Separation := Max(-OverlapX, -OverlapY);

                    // Only measure precisely when the prefilter says "close"
                    if (Separation < ClearanceMils + 25) then
                    begin
                        PairsChecked := PairsChecked + 1;
                        DistMils := ComponentMinDistance(Board, Target, Other);
                        IsOverlap := (OverlapX > 0) and (OverlapY > 0);

                        if (IsOverlap) or (DistMils < ClearanceMils) then
                        begin
                            VProps := TStringList.Create;
                            try
                                AddJSONProperty(VProps, 'a', Target.Name.Text);
                                AddJSONProperty(VProps, 'b', Other.Name.Text);
                                AddJSONProperty(VProps, 'layer', Layer2String(Target.Layer));
                                if IsOverlap then
                                    AddJSONProperty(VProps, 'type', 'bounding_box_overlap')
                                else
                                    AddJSONProperty(VProps, 'type', 'clearance');
                                AddJSONNumber(VProps, 'distance_mils', Round(DistMils * 100) / 100);
                                if IsOverlap then
                                begin
                                    AddJSONNumber(VProps, 'overlap_x_mils', Round(OverlapX * 100) / 100);
                                    AddJSONNumber(VProps, 'overlap_y_mils', Round(OverlapY * 100) / 100);
                                end;
                                AddJSONNumber(VProps, 'b_x', CoordToMils(Other.x - Board.XOrigin));
                                AddJSONNumber(VProps, 'b_y', CoordToMils(Other.y - Board.YOrigin));
                                ViolationsArray.Add(BuildJSONObject(VProps, 2));
                            finally
                                VProps.Free;
                            end;
                        end;
                    end;
                end;

                Other := Iterator.NextPCBObject;
            end;

            Board.BoardIterator_Destroy(Iterator);
            Processed.Add(Target.Name.Text);
        end;

        AddJSONInteger(ResultProps, 'checked_count', Targets.Count);
        AddJSONNumber(ResultProps, 'clearance_mils', ClearanceMils);
        AddJSONInteger(ResultProps, 'close_pairs_measured', PairsChecked);
        AddJSONInteger(ResultProps, 'violation_count', ViolationsArray.Count);

        if (MissingArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(MissingArray, 'missing_designators'))
        else
            ResultProps.Add('"missing_designators": []');

        if (ViolationsArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(ViolationsArray, 'violations', 1))
        else
            ResultProps.Add('"violations": []');

        Result := BuildJSONObject(ResultProps);
    finally
        Targets.Free;
        Processed.Free;
        MissingArray.Free;
        ViolationsArray.Free;
        ResultProps.Free;
    end;
end;

// Get all pads on every net touched by the given components (or the current
// selection when the list is empty). Returns a flat board-wide pad list -
// including pads of components outside the target set - so the caller can
// group by net and compute airline lengths. Coordinates in mils relative to
// the board origin.
function GetNetConnections(ROOT_DIR: String; DesignatorsList: TStringList): String;
var
    Board       : IPCB_Board;
    Component   : IPCB_Component;
    Iterator    : IPCB_BoardIterator;
    GrpIter     : IPCB_GroupIterator;
    Pad         : IPCB_Pad;
    NetNames    : TStringList;
    TargetNames : TStringList;
    PadsArray   : TStringList;
    PadProps    : TStringList;
    ResultProps : TStringList;
    NamesArray  : TStringList;
    MissingArray : TStringList;
    OutputLines : TStringList;
    Designator  : String;
    xorigin, yorigin : Integer;
    i           : Integer;
begin
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := 'ERROR: No PCB document is currently active';
        Exit;
    end;

    xorigin := Board.XOrigin;
    yorigin := Board.YOrigin;

    NetNames := TStringList.Create;
    TargetNames := TStringList.Create;
    PadsArray := TStringList.Create;
    ResultProps := TStringList.Create;
    NamesArray := TStringList.Create;
    MissingArray := TStringList.Create;

    try
        // Build the target component list: explicit designators, or selection
        if (DesignatorsList.Count > 0) then
        begin
            for i := 0 to DesignatorsList.Count - 1 do
            begin
                Designator := Trim(DesignatorsList[i]);
                if (Board.GetPcbComponentByRefDes(Designator) <> nil) then
                    TargetNames.Add(Designator)
                else
                    MissingArray.Add('"' + JSONEscapeString(Designator) + '"');
            end;
        end
        else
        begin
            for i := 0 to Board.SelectecObjectCount - 1 do
                if (Board.SelectecObject[i].ObjectId = eComponentObject) then
                    TargetNames.Add(Board.SelectecObject[i].Name.Text);
        end;

        if (TargetNames.Count = 0) then
        begin
            if (DesignatorsList.Count > 0) then
                Result := 'ERROR: None of the given designators is on ' + ExtractFileName(Board.FileName) +
                          ': ' + DesignatorsList.CommaText
            else
                Result := 'ERROR: No components found (no designators given and no components selected)';
            Exit;
        end;

        // Collect the set of nets touched by the target components
        for i := 0 to TargetNames.Count - 1 do
        begin
            Component := Board.GetPcbComponentByRefDes(TargetNames[i]);
            GrpIter := Component.GroupIterator_Create;
            GrpIter.SetState_FilterAll;
            GrpIter.AddFilter_ObjectSet(MkSet(ePadObject));

            Pad := GrpIter.FirstPCBObject;
            while (Pad <> nil) do
            begin
                if (Pad.Net <> nil) then
                    if (NetNames.IndexOf(Pad.Net.Name) < 0) then
                        NetNames.Add(Pad.Net.Name);
                Pad := GrpIter.NextPCBObject;
            end;

            Component.GroupIterator_Destroy(GrpIter);
        end;

        // One board-wide pass: emit every pad on any of those nets
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(ePadObject));
        Iterator.AddFilter_IPCB_LayerSet(LayerSet.AllLayers);
        Iterator.AddFilter_Method(eProcessAll);

        Pad := Iterator.FirstPCBObject;
        while (Pad <> nil) do
        begin
            if (Pad.Net <> nil) then
            begin
                if (NetNames.IndexOf(Pad.Net.Name) >= 0) then
                begin
                    PadProps := TStringList.Create;
                    try
                        AddJSONProperty(PadProps, 'net', Pad.Net.Name);
                        if (Pad.Component <> nil) then
                            AddJSONProperty(PadProps, 'designator', Pad.Component.Name.Text)
                        else
                            AddJSONProperty(PadProps, 'designator', '');
                        AddJSONProperty(PadProps, 'pin', Pad.Name);
                        AddJSONNumber(PadProps, 'x', CoordToMils(Pad.x - xorigin));
                        AddJSONNumber(PadProps, 'y', CoordToMils(Pad.y - yorigin));
                        PadsArray.Add(BuildJSONObject(PadProps, 2));
                    finally
                        PadProps.Free;
                    end;
                end;
            end;
            Pad := Iterator.NextPCBObject;
        end;

        Board.BoardIterator_Destroy(Iterator);

        // Build the result - include the resolved targets so the caller
        // knows which components were analyzed when using the selection
        for i := 0 to TargetNames.Count - 1 do
            NamesArray.Add('"' + JSONEscapeString(TargetNames[i]) + '"');
        ResultProps.Add(BuildJSONArray(NamesArray, 'targets'));
        NamesArray.Clear;
        if (MissingArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(MissingArray, 'missing_designators'))
        else
            ResultProps.Add('"missing_designators": []');

        for i := 0 to NetNames.Count - 1 do
            NamesArray.Add('"' + JSONEscapeString(NetNames[i]) + '"');

        if (NamesArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(NamesArray, 'net_names'))
        else
            ResultProps.Add('"net_names": []');

        if (PadsArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(PadsArray, 'pads', 1))
        else
            ResultProps.Add('"pads": []');

        // Potentially large (plane nets) - go through the temp-file path
        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONObject(ResultProps);
            Result := WriteJSONToFile(OutputLines, ROOT_DIR+'\temp_net_connections.json');
        finally
            OutputLines.Free;
        end;
    finally
        NetNames.Free;
        TargetNames.Free;
        PadsArray.Free;
        ResultProps.Free;
        NamesArray.Free;
        MissingArray.Free;
    end;
end;

// Place multiple components at absolute positions in a single transaction.
// Each entry in PlacementsList is 'Designator|X|Y|Rotation|Layer' where X/Y
// are mils relative to the board origin, Rotation is degrees CCW (-1 = keep
// current) and Layer is 'top', 'bottom' or '' (keep current side).
// Set a component's designator (IsName) or comment text from a spec
// 'x;y;rotation;height;stroke width;visible[;autoposition]' (mils, degrees,
// 1/0, TTextAutoposition) as get_layout reports it: x and y are the text's
// anchor, as Altium stores it. The text is placed manually positioned, or
// Altium would move it while placing it; a non-zero autoposition is set
// back afterwards. The text is added to Moved, whose stroke geometry is
// rebuilt afterwards.
procedure PlaceComponentText(Comp: IPCB_Component; IsName: Boolean; Spec: String; XO, YO: TCoord; Moved: TStringList);
var
    Txt    : IPCB_Text;
    TX, TY : TCoord;
    Parts  : TStringList;
begin
    if Trim(Spec) = '' then Exit;
    Parts := TStringList.Create;
    try
        Parts.Text := StringReplace(Spec, ';', #13#10, REPLACEALL);
        if Parts.Count < 6 then Exit;
        if IsName then Txt := Comp.Name else Txt := Comp.Comment;
        PCBServer.SendMessageToRobots(Comp.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);
        PCBServer.SendMessageToRobots(Txt.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);
        if IsName then
        begin
            Comp.NameOn := Parts[5] = '1';
            Comp.NameAutoPosition := eAutoPos_Manual;
        end
        else
        begin
            Comp.CommentOn := Parts[5] = '1';
            Comp.CommentAutoPosition := eAutoPos_Manual;
        end;
        Txt.Size := MilsToCoord(SafeStrToFloat(Parts[3]));
        Txt.Width := MilsToCoord(SafeStrToFloat(Parts[4]));
        Txt.Rotation := SafeStrToFloat(Parts[2]);
        PCBServer.SendMessageToRobots(Txt.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);
        PCBServer.SendMessageToRobots(Comp.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);
        TX := MilsToCoord(SafeStrToFloat(Parts[0])) + XO;
        TY := MilsToCoord(SafeStrToFloat(Parts[1])) + YO;
        if (TX <> Txt.XLocation) or (TY <> Txt.YLocation) then
        begin
            PCBServer.SendMessageToRobots(Txt.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);
            Txt.MoveByXY(TX - Txt.XLocation, TY - Txt.YLocation);
            PCBServer.SendMessageToRobots(Txt.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);
        end;
        if (Parts.Count > 6) and (Trim(Parts[6]) <> '') and (Trim(Parts[6]) <> '0') then
        begin
            PCBServer.SendMessageToRobots(Comp.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);
            if IsName then
                Comp.NameAutoPosition := StrToInt(Trim(Parts[6]))
            else
                Comp.CommentAutoPosition := StrToInt(Trim(Parts[6]));
            PCBServer.SendMessageToRobots(Comp.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);
        end;
        Moved.AddObject(Comp.Name.Text, Txt);
    finally
        Parts.Free;
    end;
end;

function PlaceComponentsFromList(PlacementsList: TStringList): String;
var
    Board            : IPCB_Board;
    Component        : IPCB_Component;
    ResultProps      : TStringList;
    MissingArray     : TStringList;
    PlacedArray      : TStringList;
    CompProps        : TStringList;
    Entry            : String;
    Designator       : String;
    FieldValue       : String;
    LayerStr         : String;
    LockStr          : String;
    MovedTexts       : TStringList;
    Txt              : IPCB_Text;
    NewX, NewY       : Double;
    Rotation         : Double;
    xorigin, yorigin : TCoord;
    i                : Integer;
    PlacedCount      : Integer;
begin
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := 'ERROR: No PCB document is currently active';
        Exit;
    end;

    xorigin := Board.XOrigin;
    yorigin := Board.YOrigin;

    ResultProps := TStringList.Create;
    MissingArray := TStringList.Create;
    PlacedArray := TStringList.Create;
    MovedTexts := TStringList.Create;
    PlacedCount := 0;

    try
        // Single transaction for the whole batch (one undo step)
        PCBServer.PreProcess;

        for i := 0 to PlacementsList.Count - 1 do
        begin
            Entry := Trim(PlacementsList[i]);
            if (Entry <> '') then
            begin
                Designator := Trim(GetFieldFromPipeString(Entry, 0));
                NewX := SafeStrToFloat(GetFieldFromPipeString(Entry, 1));
                NewY := SafeStrToFloat(GetFieldFromPipeString(Entry, 2));

                // Rotation is optional: missing/empty field means keep current
                FieldValue := Trim(GetFieldFromPipeString(Entry, 3));
                if (FieldValue <> '') then
                    Rotation := SafeStrToFloat(FieldValue)
                else
                    Rotation := -1;

                LayerStr := LowerCase(Trim(GetFieldFromPipeString(Entry, 4)));
                // Locked: '1' locks, '0' unlocks, '' (or absent) leaves it
                LockStr := Trim(GetFieldFromPipeString(Entry, 5));

                Component := Board.GetPcbComponentByRefDes(Designator);

                if (Component <> nil) then
                begin
                    PCBServer.SendMessageToRobots(Component.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);

                    // Change layer first: flipping mirrors the footprint, so
                    // position and rotation are applied afterwards to keep the
                    // requested values authoritative
                    if (LayerStr = 'top') and (Component.Layer = eBottomLayer) then
                        Component.Layer := eTopLayer
                    else if (LayerStr = 'bottom') and (Component.Layer = eTopLayer) then
                        Component.Layer := eBottomLayer;

                    Component.MoveToXY(MilsToCoord(NewX) + xorigin, MilsToCoord(NewY) + yorigin);

                    if (Rotation >= 0) then
                        Component.Rotation := Rotation;

                    if LockStr = '1' then
                        Component.Moveable := False
                    else if LockStr = '0' then
                        Component.Moveable := True;

                    PCBServer.SendMessageToRobots(Component.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);

                    // Designator and comment text, when given (get_layout's form)
                    PlaceComponentText(Component, True, GetFieldFromPipeString(Entry, 6), xorigin, yorigin, MovedTexts);
                    PlaceComponentText(Component, False, GetFieldFromPipeString(Entry, 7), xorigin, yorigin, MovedTexts);

                    // Report the final state as Altium sees it
                    CompProps := TStringList.Create;
                    try
                        AddJSONProperty(CompProps, 'designator', Component.Name.Text);
                        AddJSONNumber(CompProps, 'x', CoordToMils(Component.x - xorigin));
                        AddJSONNumber(CompProps, 'y', CoordToMils(Component.y - yorigin));
                        AddJSONNumber(CompProps, 'rotation', Component.Rotation);
                        AddJSONProperty(CompProps, 'layer', Layer2String(Component.Layer));
                        AddJSONBoolean(CompProps, 'locked', not Component.Moveable);
                        PlacedArray.Add(BuildJSONObject(CompProps, 2));
                    finally
                        CompProps.Free;
                    end;

                    PlacedCount := PlacedCount + 1;
                end
                else
                begin
                    MissingArray.Add('"' + JSONEscapeString(Designator) + '"');
                end;
            end;
        end;

        PCBServer.PostProcess;

        // Rebuild the stroke geometry of every text placed: batch DRC checks a
        // cached copy that scripted moves leave stale (see PlaceDesignatorsFromList)
        for i := 0 to MovedTexts.Count - 1 do
        begin
            Txt := MovedTexts.Objects[i];
            Txt.BeginModify;
            Txt.SetState_XSizeYSize;
            Txt.EndModify;
            Txt.GraphicallyInvalidate;
        end;

        // Update PCB document
        Client.SendMessage('PCB:Zoom', 'Action=Redraw', 255, Client.CurrentView);

        AddJSONInteger(ResultProps, 'placed_count', PlacedCount);

        if (MissingArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(MissingArray, 'missing_designators'))
        else
            ResultProps.Add('"missing_designators": []');

        if (PlacedArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(PlacedArray, 'components', 1))
        else
            ResultProps.Add('"components": []');

        Result := BuildJSONObject(ResultProps);
    finally
        ResultProps.Free;
        MissingArray.Free;
        PlacedArray.Free;
        MovedTexts.Free;
    end;
end;

// ---------------------------------------------------------------------------
// Silkscreen designator placement
//
// The placement itself is solved in Python (server/silkscreen.py) from a
// geometry dump. These routines export that geometry, apply the solved
// designator positions, and verify the result with Altium's own silk rules.
// ---------------------------------------------------------------------------

// Locale-safe mils string (3 decimals) for the silk dump
function SilkNum(Value: Double): String;
begin
    Result := StringReplace(FloatToStr(Round(Value * 1000) / 1000), ',', '.', REPLACEALL);
end;

function SilkLen(C: Integer): String;
begin
    Result := SilkNum(CoordToMils(C));
end;

// 'T' / 'B' for an overlay or solder mask layer, '' for any other layer
function SilkSideOfLayer(Layer: Integer): String;
begin
    Result := '';
    if (Layer = eTopOverlay) or (Layer = eTopSolder) then
        Result := 'T'
    else if (Layer = eBottomOverlay) or (Layer = eBottomSolder) then
        Result := 'B';
end;

function SilkRectStr(R: TCoordRect; XO, YO: Integer): String;
begin
    Result := SilkLen(R.Left - XO) + '|' + SilkLen(R.Bottom - YO) + '|' +
              SilkLen(R.Right - XO) + '|' + SilkLen(R.Top - YO);
end;

// True for designator/comment strings that are switched off on the component
function SilkTextHidden(Txt: IPCB_Text): Boolean;
begin
    Result := False;
    if Txt.IsDesignator then
    begin
        if (Txt.Component <> nil) then
            Result := not Txt.Component.NameOn;
    end
    else if Txt.IsComment then
    begin
        if (Txt.Component <> nil) then
            Result := not Txt.Component.CommentOn;
    end;
end;

// A pad's solder mask opening on MaskLayer as 'l|b|r|t|flag', or '' when it
// has none there. BoundingRectangleOnLayer can come back shifted from the pad
// for some shapes (seen on an offset SOT-89 tab, TopShape 10, 55 mil off), so
// the result is its union with the pad's own rectangle. flag 1 marks pads
// where the two disagree; the solver treats those as plain rectangles.
function SilkPadMaskStr(Pad: IPCB_Pad; MaskLayer: Integer; XO, YO: Integer): String;
var
    R, C        : TCoordRect;
    L, B, Rt, T : Integer;
    Flag        : String;
begin
    Result := '';
    R := Pad.BoundingRectangleOnLayer(MaskLayer);
    if (R.Right <= R.Left) then
        Exit;
    C := Pad.BoundingRectangle;
    L := R.Left;
    B := R.Bottom;
    Rt := R.Right;
    T := R.Top;
    Flag := '0';
    if (C.Left < L) then begin L := C.Left; Flag := '1'; end;
    if (C.Bottom < B) then begin B := C.Bottom; Flag := '1'; end;
    if (C.Right > Rt) then begin Rt := C.Right; Flag := '1'; end;
    if (C.Top > T) then begin T := C.Top; Flag := '1'; end;
    Result := SilkLen(L - XO) + '|' + SilkLen(B - YO) + '|' + SilkLen(Rt - XO) + '|' +
              SilkLen(T - YO) + '|' + Flag;
end;

// Export everything the silkscreen solver needs to ROOT_DIR\silk_data.txt,
// one pipe-delimited line per object, mils relative to the board origin:
//   B|file                                   the board's file path
//   RULE|S2S|clearance, RULE|S2M|clearance   largest enabled silk rules
//   RULE|EDGE|outline|cutout                 largest text-to-board-edge
//                                            clearances (Board Outline Clearance)
//   O|kind|vx|vy|cx|cy|radius|a1|a2          board outline (kind 0 line, 1 arc)
//   K|x1|y1|x2|y2|...                        board cutout contour
//   C|des|side|x|y|rot|nameon|l|b|r|t|tl|tb|tr|tt|trot|size|width|autopos|mirror|pattern|truetype
//                                            component (bbox without name/comment,
//                                            then the designator text box)
//   Y|owner|l|b|r|t                          3D body extent
//   ST|side|owner|x1|y1|x2|y2|w              silk track
//   SA|side|owner|cx|cy|r|a1|a2|w            silk arc
//   SX|side|owner|kind|l|b|r|t|stroke|tt|rot silk text (D designator, C comment, F free)
//                                            free text adds |text
//   SB|side|owner|l|b|r|t                    silk fill / region extent
//   MP|side|owner|pin|x|y|rot|shape|xs|ys|l|b|r|t|shifted   pad solder mask opening
//   MV|side|owner|x|y|diameter               untented via opening
//   MT|side|owner|x1|y1|x2|y2|w, MB|side|owner|l|b|r|t   solder mask layer objects
function ExportSilkscreenData(ROOT_DIR: String): String;
var
    Board     : IPCB_Board;
    Iterator  : IPCB_BoardIterator;
    Prim      : IPCB_Primitive;
    Comp      : IPCB_Component;
    Lines     : TStringList;
    R, T      : TCoordRect;
    XO, YO    : Integer;
    I         : Integer;
    Side      : String;
    Owner     : String;
    Kind      : String;
    Flag      : String;
    Flag2     : String;
    Detail    : String;
    ObjId     : Integer;
    PrimLayer : Integer;
    Wanted    : Boolean;
    FileName  : String;
    S2S, S2M  : Double;
    EdgeOut   : Double;
    EdgeCut   : Double;
    IsSilk    : Boolean;
    IsMask    : Boolean;
    Diameter  : Integer;
begin
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := 'ERROR: No PCB document is currently active';
        Exit;
    end;

    XO := Board.XOrigin;
    YO := Board.YOrigin;
    S2S := -1;
    S2M := -1;
    EdgeOut := -1;
    EdgeCut := -1;
    Lines := TStringList.Create;

    try
        Lines.Add('V|1');
        Lines.Add('B|' + Board.FileName);

        // Design rules: the largest enabled silk clearances
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eRuleObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Prim := Iterator.FirstPCBObject;
        while (Prim <> nil) do
        begin
            if Prim.Enabled then
            begin
                if (Prim.RuleKind = eRule_SilkToSilkClearance) then
                begin
                    if (CoordToMils(Prim.SilkToSilkClearance) > S2S) then
                        S2S := CoordToMils(Prim.SilkToSilkClearance);
                end
                else if (Prim.RuleKind = eRule_SilkToSolderMaskClearance) then
                begin
                    if (CoordToMils(Prim.SilkToMaskGap) > S2M) then
                        S2M := CoordToMils(Prim.SilkToMaskGap);
                end
                else if (Prim.RuleKind = eRule_BoardOutlineClearance) then
                begin
                    // Per-object table; the rule's Gap is only the generic value
                    if (CoordToMils(Prim.GetClearance(eObjectClearanceID_Text, eObjectClearanceID_OutlineEdge)) > EdgeOut) then
                        EdgeOut := CoordToMils(Prim.GetClearance(eObjectClearanceID_Text, eObjectClearanceID_OutlineEdge));
                    if (CoordToMils(Prim.GetClearance(eObjectClearanceID_Text, eObjectClearanceID_CutoutEdge)) > EdgeCut) then
                        EdgeCut := CoordToMils(Prim.GetClearance(eObjectClearanceID_Text, eObjectClearanceID_CutoutEdge));
                end;
            end;
            Prim := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);
        Lines.Add('RULE|S2S|' + SilkNum(S2S));
        Lines.Add('RULE|S2M|' + SilkNum(S2M));
        if (EdgeOut >= 0) then
            Lines.Add('RULE|EDGE|' + SilkNum(EdgeOut) + '|' + SilkNum(EdgeCut));

        // Board outline, vertex by vertex (arcs start at their vertex)
        for I := 0 to Board.BoardOutline.PointCount - 1 do
            Lines.Add('O|' + IntToStr(Board.BoardOutline.Segments[I].Kind) + '|' +
                SilkLen(Board.BoardOutline.Segments[I].vx - XO) + '|' +
                SilkLen(Board.BoardOutline.Segments[I].vy - YO) + '|' +
                SilkLen(Board.BoardOutline.Segments[I].cx - XO) + '|' +
                SilkLen(Board.BoardOutline.Segments[I].cy - YO) + '|' +
                SilkLen(Board.BoardOutline.Segments[I].Radius) + '|' +
                SilkNum(Board.BoardOutline.Segments[I].Angle1) + '|' +
                SilkNum(Board.BoardOutline.Segments[I].Angle2));

        // Components and their designator text boxes
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eComponentObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Comp := Iterator.FirstPCBObject;
        while (Comp <> nil) do
        begin
            R := Comp.BoundingRectangleNoNameComment;
            T := Comp.Name.BoundingRectangle;
            if Comp.NameOn then Flag := '1' else Flag := '0';
            Kind := '0';
            if Comp.Name.MirrorFlag then Kind := '1';
            Flag2 := '0';
            if Comp.Name.UseTTFonts then Flag2 := '1';
            Lines.Add('C|' + Comp.Name.Text + '|' + SilkSideOfLayer(Comp.Name.Layer) + '|' +
                SilkLen(Comp.x - XO) + '|' + SilkLen(Comp.y - YO) + '|' +
                SilkNum(Comp.Rotation) + '|' + Flag + '|' +
                SilkRectStr(R, XO, YO) + '|' + SilkRectStr(T, XO, YO) + '|' +
                SilkNum(Comp.Name.Rotation) + '|' + SilkLen(Comp.Name.Size) + '|' +
                SilkLen(Comp.Name.Width) + '|' + IntToStr(Comp.NameAutoPosition) + '|' +
                Kind + '|' + Comp.Pattern + '|' + Flag2);
            Comp := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);

        // One pass over every other primitive kind the solver cares about
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject, eTextObject, eFillObject,
                                           eRegionObject, ePadObject, eViaObject, eComponentBodyObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Prim := Iterator.FirstPCBObject;
        while (Prim <> nil) do
        begin
            // Every property read leaks a little memory in the script engine
            // (about 40 MB per export on a 40k-object board), so each object's
            // kind and layer are read once, objects that produce no line are
            // skipped before anything else is read, and the owner is read
            // only for the rest
            ObjId := Prim.ObjectId;
            PrimLayer := Prim.Layer;
            IsSilk := (PrimLayer = eTopOverlay) or (PrimLayer = eBottomOverlay);
            IsMask := (PrimLayer = eTopSolder) or (PrimLayer = eBottomSolder);
            Wanted := IsSilk or IsMask or (ObjId = ePadObject) or (ObjId = eViaObject) or
                      (ObjId = eComponentBodyObject) or (ObjId = eRegionObject);
            Owner := '';
            if Wanted then
                if Prim.InComponent then
                begin
                    Comp := Prim.Component;
                    if (Comp <> nil) then
                        Owner := Comp.Name.Text;
                end;
            Side := SilkSideOfLayer(PrimLayer);

            if not Wanted then
                Side := Side        // nothing to export
            else if (ObjId = eTrackObject) then
            begin
                if IsSilk or IsMask then
                begin
                    if IsSilk then Kind := 'ST' else Kind := 'MT';
                    Lines.Add(Kind + '|' + Side + '|' + Owner + '|' +
                        SilkLen(Prim.X1 - XO) + '|' + SilkLen(Prim.Y1 - YO) + '|' +
                        SilkLen(Prim.X2 - XO) + '|' + SilkLen(Prim.Y2 - YO) + '|' +
                        SilkLen(Prim.Width));
                end;
            end
            else if (ObjId = eArcObject) then
            begin
                if IsSilk then
                    Lines.Add('SA|' + Side + '|' + Owner + '|' +
                        SilkLen(Prim.XCenter - XO) + '|' + SilkLen(Prim.YCenter - YO) + '|' +
                        SilkLen(Prim.Radius) + '|' + SilkNum(Prim.StartAngle) + '|' +
                        SilkNum(Prim.EndAngle) + '|' + SilkLen(Prim.LineWidth))
                else if IsMask then
                    Lines.Add('MB|' + Side + '|' + Owner + '|' + SilkRectStr(Prim.BoundingRectangle, XO, YO));
            end
            else if (ObjId = eTextObject) then
            begin
                if IsSilk then
                begin
                    if (not SilkTextHidden(Prim)) then
                    begin
                        if Prim.IsDesignator then Kind := 'D'
                        else if Prim.IsComment then Kind := 'C'
                        else Kind := 'F';
                        Flag := '0';
                        if Prim.UseTTFonts then Flag := '1';
                        Detail := '';
                        if (Kind = 'F') then
                            Detail := '|' + StringReplace(Prim.Text, '|', '/', REPLACEALL);
                        Lines.Add('SX|' + Side + '|' + Owner + '|' + Kind + '|' +
                            SilkRectStr(Prim.BoundingRectangle, XO, YO) + '|' +
                            SilkLen(Prim.Width) + '|' + Flag + '|' + SilkNum(Prim.Rotation) + Detail);
                    end;
                end;
            end
            else if (ObjId = eFillObject) then
            begin
                if IsSilk then
                    Lines.Add('SB|' + Side + '|' + Owner + '|' + SilkRectStr(Prim.BoundingRectangle, XO, YO))
                else if IsMask then
                    Lines.Add('MB|' + Side + '|' + Owner + '|' + SilkRectStr(Prim.BoundingRectangle, XO, YO));
            end
            else if (ObjId = eRegionObject) then
            begin
                if (Prim.Kind = eRegionKind_BoardCutout) then
                begin
                    // Contour vertices; a 'Layer Stack Region' also reports this
                    // kind and spans the whole board - the solver drops those
                    Kind := 'K';
                    for I := 0 to Prim.MainContour.Count - 1 do
                        Kind := Kind + '|' + SilkLen(Prim.MainContour.x[I] - XO) + '|' +
                                SilkLen(Prim.MainContour.y[I] - YO);
                    Lines.Add(Kind);
                end
                else if IsSilk then
                    Lines.Add('SB|' + Side + '|' + Owner + '|' + SilkRectStr(Prim.BoundingRectangle, XO, YO))
                else if IsMask then
                    Lines.Add('MB|' + Side + '|' + Owner + '|' + SilkRectStr(Prim.BoundingRectangle, XO, YO));
            end
            else if (ObjId = ePadObject) then
            begin
                // Mask opening per side (see SilkPadMaskStr)
                if ((PrimLayer = eTopLayer) or (PrimLayer = eMultiLayer)) and (not Prim.IsTenting_Top) then
                begin
                    Kind := SilkPadMaskStr(Prim, eTopSolder, XO, YO);
                    if (Kind <> '') then
                        Lines.Add('MP|T|' + Owner + '|' + Prim.Name + '|' +
                            SilkLen(Prim.x - XO) + '|' + SilkLen(Prim.y - YO) + '|' +
                            SilkNum(Prim.Rotation) + '|' + IntToStr(Prim.TopShape) + '|' +
                            SilkLen(Prim.TopXSize) + '|' + SilkLen(Prim.TopYSize) + '|' + Kind);
                end;
                if ((PrimLayer = eBottomLayer) or (PrimLayer = eMultiLayer)) and (not Prim.IsTenting_Bottom) then
                begin
                    Kind := SilkPadMaskStr(Prim, eBottomSolder, XO, YO);
                    if (Kind <> '') then
                        Lines.Add('MP|B|' + Owner + '|' + Prim.Name + '|' +
                            SilkLen(Prim.x - XO) + '|' + SilkLen(Prim.y - YO) + '|' +
                            SilkNum(Prim.Rotation) + '|' + IntToStr(Prim.BotShape) + '|' +
                            SilkLen(Prim.BotXSize) + '|' + SilkLen(Prim.BotYSize) + '|' + Kind);
                end;
            end
            else if (ObjId = eViaObject) then
            begin
                Diameter := Prim.Size;
                if (Prim.SolderMaskExpansion > 0) then
                    Diameter := Diameter + 2 * Prim.SolderMaskExpansion;
                if Prim.IntersectLayer(eTopLayer) and (not Prim.IsTenting_Top) then
                    Lines.Add('MV|T|' + Owner + '|' + SilkLen(Prim.x - XO) + '|' + SilkLen(Prim.y - YO) + '|' +
                        SilkLen(Diameter));
                if Prim.IntersectLayer(eBottomLayer) and (not Prim.IsTenting_Bottom) then
                    Lines.Add('MV|B|' + Owner + '|' + SilkLen(Prim.x - XO) + '|' + SilkLen(Prim.y - YO) + '|' +
                        SilkLen(Diameter));
            end
            else if (ObjId = eComponentBodyObject) then
            begin
                if (Owner <> '') then
                    Lines.Add('Y|' + Owner + '|' + SilkRectStr(Prim.BoundingRectangle, XO, YO));
            end;

            Prim := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);

        FileName := ROOT_DIR + 'silk_data.txt';
        Lines.SaveToFile(FileName);
        Result := '{"file": "' + JSONEscapeString(FileName) + '", "line_count": ' + IntToStr(Lines.Count) + '}';
    finally
        Lines.Free;
    end;
end;

// Move designators so their text box is centred on a given point.
// Each entry is 'Designator|CX|CY|Rotation|Height|StrokeWidth|Visible' in
// mils relative to the board origin; an empty field keeps the current value
// (Visible is 1 or 0). Positioning by box centre makes the result independent
// of the text anchor, justification and bottom-side mirroring. The whole
// batch is one undo step.
function PlaceDesignatorsFromList(EntriesList: TStringList): String;
var
    Board        : IPCB_Board;
    Comp         : IPCB_Component;
    Txt          : IPCB_Text;
    R            : TCoordRect;
    Entry        : String;
    Designator   : String;
    FieldValue   : String;
    ResultProps  : TStringList;
    MissingArray : TStringList;
    PlacedArray  : TStringList;
    MovedTexts   : TStringList;
    TextProps    : TStringList;
    XO, YO       : Integer;
    TargetX      : Integer;
    TargetY      : Integer;
    DX, DY       : Integer;
    Pass         : Integer;
    i            : Integer;
begin
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := 'ERROR: No PCB document is currently active';
        Exit;
    end;

    XO := Board.XOrigin;
    YO := Board.YOrigin;
    ResultProps := TStringList.Create;
    MissingArray := TStringList.Create;
    PlacedArray := TStringList.Create;
    MovedTexts := TStringList.Create;

    try
        PCBServer.PreProcess;

        for i := 0 to EntriesList.Count - 1 do
        begin
            Entry := Trim(EntriesList[i]);
            if (Entry <> '') then
            begin
                Designator := Trim(GetFieldFromPipeString(Entry, 0));
                Comp := Board.GetPcbComponentByRefDes(Designator);

                if (Comp = nil) then
                    MissingArray.Add('"' + JSONEscapeString(Designator) + '"')
                else
                begin
                    Txt := Comp.Name;
                    PCBServer.SendMessageToRobots(Comp.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);
                    PCBServer.SendMessageToRobots(Txt.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);

                    FieldValue := Trim(GetFieldFromPipeString(Entry, 6));
                    if (FieldValue = '0') then
                        Comp.NameOn := False
                    else if (FieldValue = '1') then
                        Comp.NameOn := True;

                    // Manual, or Altium re-autopositions the text on the next move
                    Comp.NameAutoPosition := eAutoPos_Manual;

                    FieldValue := Trim(GetFieldFromPipeString(Entry, 4));
                    if (FieldValue <> '') then
                        Txt.Size := MilsToCoord(SafeStrToFloat(FieldValue));
                    FieldValue := Trim(GetFieldFromPipeString(Entry, 5));
                    if (FieldValue <> '') then
                        Txt.Width := MilsToCoord(SafeStrToFloat(FieldValue));
                    FieldValue := Trim(GetFieldFromPipeString(Entry, 3));
                    if (FieldValue <> '') then
                        Txt.Rotation := SafeStrToFloat(FieldValue);

                    PCBServer.SendMessageToRobots(Txt.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);
                    PCBServer.SendMessageToRobots(Comp.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);

                    // Move only after the rotation is committed: mid-modify the
                    // box turns about its centre, but Altium can commit the
                    // turn about another pivot, so measure the committed box.
                    // A second pass corrects any residual shift.
                    FieldValue := Trim(GetFieldFromPipeString(Entry, 1));
                    if (FieldValue <> '') and (Trim(GetFieldFromPipeString(Entry, 2)) <> '') then
                    begin
                        TargetX := MilsToCoord(SafeStrToFloat(FieldValue)) + XO;
                        TargetY := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 2)))) + YO;
                        for Pass := 1 to 2 do
                        begin
                            R := Txt.BoundingRectangle;
                            DX := TargetX - (R.Left + (R.Right - R.Left) div 2);
                            DY := TargetY - (R.Bottom + (R.Top - R.Bottom) div 2);
                            if (Abs(DX) > 1) or (Abs(DY) > 1) then
                            begin
                                PCBServer.SendMessageToRobots(Txt.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);
                                Txt.MoveByXY(DX, DY);
                                PCBServer.SendMessageToRobots(Txt.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);
                            end;
                        end;
                    end;

                    MovedTexts.AddObject(Designator, Txt);

                    // Report the final text box as Altium sees it
                    R := Txt.BoundingRectangle;
                    TextProps := TStringList.Create;
                    try
                        AddJSONProperty(TextProps, 'designator', Comp.Name.Text);
                        AddJSONNumber(TextProps, 'cx', CoordToMils(R.Left + (R.Right - R.Left) div 2 - XO));
                        AddJSONNumber(TextProps, 'cy', CoordToMils(R.Bottom + (R.Top - R.Bottom) div 2 - YO));
                        AddJSONNumber(TextProps, 'width', CoordToMils(R.Right - R.Left));
                        AddJSONNumber(TextProps, 'height', CoordToMils(R.Top - R.Bottom));
                        AddJSONNumber(TextProps, 'rotation', Txt.Rotation);
                        AddJSONNumber(TextProps, 'text_height', CoordToMils(Txt.Size));
                        AddJSONNumber(TextProps, 'stroke_width', CoordToMils(Txt.Width));
                        AddJSONBoolean(TextProps, 'visible', Comp.NameOn);
                        PlacedArray.Add(BuildJSONObject(TextProps, 2));
                    finally
                        TextProps.Free;
                    end;
                end;
            end;
        end;

        PCBServer.PostProcess;

        // Rebuild the stroke geometry of every moved text: batch DRC checks a
        // cached copy that scripted moves and resizes leave stale, reporting
        // collisions (and missing real ones) at the old spot. Done after the
        // undo group closes: inside it the rebuild does not stick.
        for i := 0 to MovedTexts.Count - 1 do
        begin
            Txt := MovedTexts.Objects[i];
            Txt.BeginModify;
            Txt.SetState_XSizeYSize;
            Txt.EndModify;
            Txt.GraphicallyInvalidate;
        end;
        Client.SendMessage('PCB:Zoom', 'Action=Redraw', 255, Client.CurrentView);

        AddJSONInteger(ResultProps, 'placed_count', PlacedArray.Count);
        if (MissingArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(MissingArray, 'missing_designators'))
        else
            ResultProps.Add('"missing_designators": []');
        if (PlacedArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(PlacedArray, 'designators', 1))
        else
            ResultProps.Add('"designators": []');

        Result := BuildJSONObject(ResultProps);
    finally
        ResultProps.Free;
        MissingArray.Free;
        PlacedArray.Free;
        MovedTexts.Free;
    end;
end;

// Verify designator silkscreen with Altium's own rule engine. Each visible
// designator in the list (all visible designators when the list is empty) is
// tested against nearby silk with the Silk To Silk Clearance rule and against
// pads, vias and solder mask objects with the Silk To Solder Mask Clearance
// rule, and against the board edge with the Board Outline Clearance rule,
// through Rule.ActualCheck - the same test a batch DRC runs.
function CheckSilkscreen(DesignatorsList: TStringList): String;
var
    Board           : IPCB_Board;
    Iterator        : IPCB_BoardIterator;
    SIter           : IPCB_SpatialIterator;
    Comp            : IPCB_Component;
    Txt             : IPCB_Text;
    Prim            : IPCB_Primitive;
    Rule            : IPCB_Rule;
    Targets         : TStringList;
    MissingArray    : TStringList;
    ViolationsArray : TStringList;
    VProps          : TStringList;
    ResultProps     : TStringList;
    R, PR           : TCoordRect;
    XO, YO          : Integer;
    Margin          : Integer;
    SilkLayer       : Integer;
    MaskLayer       : Integer;
    CopperLayer     : Integer;
    i               : Integer;
    RuleName        : String;
    Detail          : String;
    Owner           : String;
    HiddenCount     : Integer;
    CheckedCount    : Integer;
    DirtyCount      : Integer;
    Dirty           : Boolean;
    Skip            : Boolean;
begin
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := 'ERROR: No PCB document is currently active';
        Exit;
    end;

    XO := Board.XOrigin;
    YO := Board.YOrigin;
    // Search radius around each text box; larger than any sane silk clearance
    Margin := MilsToCoord(30);
    HiddenCount := 0;
    CheckedCount := 0;
    DirtyCount := 0;

    Targets := TStringList.Create;
    MissingArray := TStringList.Create;
    ViolationsArray := TStringList.Create;
    ResultProps := TStringList.Create;

    try
        if (DesignatorsList.Count > 0) then
        begin
            for i := 0 to DesignatorsList.Count - 1 do
            begin
                if (Board.GetPcbComponentByRefDes(Trim(DesignatorsList[i])) <> nil) then
                    Targets.Add(Trim(DesignatorsList[i]))
                else
                    MissingArray.Add('"' + JSONEscapeString(Trim(DesignatorsList[i])) + '"');
            end;
        end
        else
        begin
            Iterator := Board.BoardIterator_Create;
            Iterator.AddFilter_ObjectSet(MkSet(eComponentObject));
            Iterator.AddFilter_LayerSet(AllLayers);
            Iterator.AddFilter_Method(eProcessAll);
            Comp := Iterator.FirstPCBObject;
            while (Comp <> nil) do
            begin
                Targets.Add(Comp.Name.Text);
                Comp := Iterator.NextPCBObject;
            end;
            Board.BoardIterator_Destroy(Iterator);
        end;

        for i := 0 to Targets.Count - 1 do
        begin
            Comp := Board.GetPcbComponentByRefDes(Targets[i]);
            Txt := Comp.Name;
            SilkLayer := Txt.Layer;

            if (not Comp.NameOn) or ((SilkLayer <> eTopOverlay) and (SilkLayer <> eBottomOverlay)) then
                HiddenCount := HiddenCount + 1
            else
            begin
                CheckedCount := CheckedCount + 1;
                Dirty := False;
                if (SilkLayer = eTopOverlay) then
                begin
                    MaskLayer := eTopSolder;
                    CopperLayer := eTopLayer;
                end
                else
                begin
                    MaskLayer := eBottomSolder;
                    CopperLayer := eBottomLayer;
                end;

                R := Txt.BoundingRectangle;
                SIter := Board.SpatialIterator_Create;
                SIter.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject, eTextObject, eFillObject,
                                                eRegionObject, ePadObject, eViaObject));
                SIter.AddFilter_LayerSet(AllLayers);
                SIter.AddFilter_Area(R.Left - Margin, R.Bottom - Margin, R.Right + Margin, R.Top + Margin);

                Prim := SIter.FirstPCBObject;
                while (Prim <> nil) do
                begin
                    RuleName := '';
                    if (Prim.I_ObjectAddress <> Txt.I_ObjectAddress) then
                    begin
                        if (Prim.Layer = SilkLayer) then
                        begin
                            // No short-circuit evaluation in DelphiScript:
                            // only ask text objects whether they are hidden
                            Skip := False;
                            if (Prim.ObjectId = eTextObject) then
                                Skip := SilkTextHidden(Prim);
                            if not Skip then
                            begin
                                Rule := Board.FindDominantRuleForObjectPair(Txt, Prim, eRule_SilkToSilkClearance);
                                if (Rule <> nil) then
                                    if (Rule.ActualCheck(Txt, Prim) <> nil) then
                                        RuleName := 'silk_to_silk';
                            end;
                        end
                        else if (((Prim.ObjectId = ePadObject) and
                                  ((Prim.Layer = CopperLayer) or (Prim.Layer = eMultiLayer))) or
                                 (Prim.ObjectId = eViaObject) or (Prim.Layer = MaskLayer)) then
                        begin
                            Rule := Board.FindDominantRuleForObjectPair(Txt, Prim, eRule_SilkToSolderMaskClearance);
                            if (Rule <> nil) then
                                if (Rule.ActualCheck(Txt, Prim) <> nil) or (Rule.ActualCheck(Prim, Txt) <> nil) then
                                    RuleName := 'silk_to_mask';
                        end;
                    end;

                    if (RuleName <> '') then
                    begin
                        Dirty := True;
                        Owner := '';
                        if Prim.InComponent then
                            if (Prim.Component <> nil) then
                                Owner := Prim.Component.Name.Text;
                        Detail := '';
                        if (Prim.ObjectId = ePadObject) then
                            Detail := Prim.Name
                        else if (Prim.ObjectId = eTextObject) then
                            Detail := Prim.Text;

                        PR := Prim.BoundingRectangle;
                        VProps := TStringList.Create;
                        try
                            AddJSONProperty(VProps, 'designator', Comp.Name.Text);
                            AddJSONProperty(VProps, 'rule', RuleName);
                            AddJSONProperty(VProps, 'object', Prim.ObjectIDString);
                            AddJSONProperty(VProps, 'owner', Owner);
                            AddJSONProperty(VProps, 'detail', Detail);
                            if (RuleName = 'silk_to_silk') then
                                AddJSONNumber(VProps, 'distance_mils', Round(CoordToMils(Board.PrimPrimDistance(Txt, Prim)) * 100) / 100);
                            AddJSONNumber(VProps, 'object_x', CoordToMils(PR.Left + (PR.Right - PR.Left) div 2 - XO));
                            AddJSONNumber(VProps, 'object_y', CoordToMils(PR.Bottom + (PR.Top - PR.Bottom) div 2 - YO));
                            ViolationsArray.Add(BuildJSONObject(VProps, 2));
                        finally
                            VProps.Free;
                        end;
                    end;

                    Prim := SIter.NextPCBObject;
                end;
                Board.SpatialIterator_Destroy(SIter);

                // Board Outline Clearance: text to the board edge and cutouts,
                // measured from the text's bounding box
                Rule := Board.FindDominantRuleForObject(Txt, eRule_BoardOutlineClearance);
                if (Rule <> nil) then
                    if (Rule.ActualCheck(Txt, Board.BoardOutline) <> nil) then
                    begin
                        Dirty := True;
                        VProps := TStringList.Create;
                        try
                            AddJSONProperty(VProps, 'designator', Comp.Name.Text);
                            AddJSONProperty(VProps, 'rule', 'board_edge');
                            AddJSONProperty(VProps, 'object', 'Board outline');
                            AddJSONProperty(VProps, 'owner', '');
                            AddJSONProperty(VProps, 'detail', '');
                            AddJSONNumber(VProps, 'distance_mils', Round(CoordToMils(Board.PrimPrimDistance(Txt, Board.BoardOutline)) * 100) / 100);
                            ViolationsArray.Add(BuildJSONObject(VProps, 2));
                        finally
                            VProps.Free;
                        end;
                    end;

                if Dirty then
                    DirtyCount := DirtyCount + 1;
            end;
        end;

        AddJSONInteger(ResultProps, 'checked_count', CheckedCount);
        AddJSONInteger(ResultProps, 'hidden_count', HiddenCount);
        AddJSONInteger(ResultProps, 'designators_with_violations', DirtyCount);
        AddJSONInteger(ResultProps, 'violation_count', ViolationsArray.Count);
        if (MissingArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(MissingArray, 'missing_designators'))
        else
            ResultProps.Add('"missing_designators": []');
        if (ViolationsArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(ViolationsArray, 'violations', 1))
        else
            ResultProps.Add('"violations": []');

        Result := BuildJSONObject(ResultProps);
    finally
        Targets.Free;
        MissingArray.Free;
        ViolationsArray.Free;
        ResultProps.Free;
    end;
end;

// Check one free silk primitive (a label-block link) with Altium's silk
// rules, as CheckSilkscreen does for designators: one JSON violation per
// problem, tagged with the request item it came from.
procedure SilkGraphicViolations(Board: IPCB_Board; Prim: IPCB_Primitive; ItemIndex: Integer; ViolationsArray: TStringList);
var
    SIter       : IPCB_SpatialIterator;
    Other       : IPCB_Primitive;
    Rule        : IPCB_Rule;
    R           : TCoordRect;
    Margin      : Integer;
    MaskLayer   : Integer;
    CopperLayer : Integer;
    RuleName    : String;
    Owner       : String;
    Detail      : String;
    Skip        : Boolean;
    VProps      : TStringList;
begin
    if (Prim.Layer = eTopOverlay) then
    begin
        MaskLayer := eTopSolder;
        CopperLayer := eTopLayer;
    end
    else
    begin
        MaskLayer := eBottomSolder;
        CopperLayer := eBottomLayer;
    end;
    Margin := MilsToCoord(30);
    R := Prim.BoundingRectangle;
    SIter := Board.SpatialIterator_Create;
    SIter.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject, eTextObject, eFillObject,
                                    eRegionObject, ePadObject, eViaObject));
    SIter.AddFilter_LayerSet(AllLayers);
    SIter.AddFilter_Area(R.Left - Margin, R.Bottom - Margin, R.Right + Margin, R.Top + Margin);
    Other := SIter.FirstPCBObject;
    while (Other <> nil) do
    begin
        RuleName := '';
        if (Other.I_ObjectAddress <> Prim.I_ObjectAddress) then
        begin
            if (Other.Layer = Prim.Layer) then
            begin
                Skip := False;
                if (Other.ObjectId = eTextObject) then
                    Skip := SilkTextHidden(Other);
                if not Skip then
                begin
                    Rule := Board.FindDominantRuleForObjectPair(Prim, Other, eRule_SilkToSilkClearance);
                    if (Rule <> nil) then
                        if (Rule.ActualCheck(Prim, Other) <> nil) then
                            RuleName := 'silk_to_silk';
                end;
            end
            else if (((Other.ObjectId = ePadObject) and
                      ((Other.Layer = CopperLayer) or (Other.Layer = eMultiLayer))) or
                     (Other.ObjectId = eViaObject) or (Other.Layer = MaskLayer)) then
            begin
                Rule := Board.FindDominantRuleForObjectPair(Prim, Other, eRule_SilkToSolderMaskClearance);
                if (Rule <> nil) then
                    if (Rule.ActualCheck(Prim, Other) <> nil) or (Rule.ActualCheck(Other, Prim) <> nil) then
                        RuleName := 'silk_to_mask';
            end;
        end;
        if (RuleName <> '') then
        begin
            Owner := '';
            if Other.InComponent then
                if (Other.Component <> nil) then
                    Owner := Other.Component.Name.Text;
            Detail := '';
            if (Other.ObjectId = ePadObject) then
                Detail := Other.Name
            else if (Other.ObjectId = eTextObject) then
                Detail := Other.Text;
            VProps := TStringList.Create;
            try
                AddJSONInteger(VProps, 'item', ItemIndex);
                AddJSONProperty(VProps, 'rule', RuleName);
                AddJSONProperty(VProps, 'object', Other.ObjectIDString);
                AddJSONProperty(VProps, 'owner', Owner);
                AddJSONProperty(VProps, 'detail', Detail);
                ViolationsArray.Add(BuildJSONObject(VProps, 2));
            finally
                VProps.Free;
            end;
        end;
        Other := SIter.NextPCBObject;
    end;
    Board.SpatialIterator_Destroy(SIter);

    Rule := Board.FindDominantRuleForObject(Prim, eRule_BoardOutlineClearance);
    if (Rule <> nil) then
        if (Rule.ActualCheck(Prim, Board.BoardOutline) <> nil) then
        begin
            VProps := TStringList.Create;
            try
                AddJSONInteger(VProps, 'item', ItemIndex);
                AddJSONProperty(VProps, 'rule', 'board_edge');
                AddJSONProperty(VProps, 'object', 'Board outline');
                AddJSONProperty(VProps, 'owner', '');
                AddJSONProperty(VProps, 'detail', '');
                ViolationsArray.Add(BuildJSONObject(VProps, 2));
            finally
                VProps.Free;
            end;
        end;
end;

// The free silk primitive matching a '-' item (without the '-'), or nil.
// Tracks match by end points (either direction), arcs by centre, radius and
// angles, text by its string and the centre of its box.
function FindSilkGraphic(Board: IPCB_Board; Entry: String; Layer: Integer): IPCB_Primitive;
var
    Iterator  : IPCB_BoardIterator;
    Prim      : IPCB_Primitive;
    Kind      : String;
    R         : TCoordRect;
    Tol       : Integer;
    X1, Y1    : Integer;
    X2, Y2    : Integer;
    CR        : Integer;
    A1, A2    : Integer;
    TextValue : String;
    Hit       : Boolean;
begin
    Result := nil;
    Tol := MilsToCoord(0.2);
    Kind := GetFieldFromPipeString(Entry, 0);
    X1 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 2)))) + Board.XOrigin;
    Y1 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 3)))) + Board.YOrigin;
    X2 := 0;
    Y2 := 0;
    CR := 0;
    A1 := 0;
    A2 := 0;
    TextValue := '';
    if (Kind = 'T') then
    begin
        X2 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 4)))) + Board.XOrigin;
        Y2 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 5)))) + Board.YOrigin;
    end
    else if (Kind = 'A') then
    begin
        CR := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 4))));
        A1 := Round(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 5))) * 100);
        A2 := Round(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 6))) * 100);
    end
    else
        TextValue := GetFieldFromPipeString(Entry, 7);

    Iterator := Board.BoardIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject, eTextObject));
    Iterator.AddFilter_IPCB_LayerSet(MkSet(Layer));
    Iterator.AddFilter_Method(eProcessAll);
    Prim := Iterator.FirstPCBObject;
    while (Prim <> nil) do
    begin
        Hit := False;
        if not Prim.InComponent then
        begin
            if (Kind = 'T') and (Prim.ObjectId = eTrackObject) then
            begin
                if (Abs(Prim.X1 - X1) <= Tol) and (Abs(Prim.Y1 - Y1) <= Tol) and
                   (Abs(Prim.X2 - X2) <= Tol) and (Abs(Prim.Y2 - Y2) <= Tol) then
                    Hit := True
                else if (Abs(Prim.X1 - X2) <= Tol) and (Abs(Prim.Y1 - Y2) <= Tol) and
                        (Abs(Prim.X2 - X1) <= Tol) and (Abs(Prim.Y2 - Y1) <= Tol) then
                    Hit := True;
            end
            else if (Kind = 'A') and (Prim.ObjectId = eArcObject) then
            begin
                if (Abs(Prim.XCenter - X1) <= Tol) and (Abs(Prim.YCenter - Y1) <= Tol) and
                   (Abs(Prim.Radius - CR) <= Tol) and (Abs(Round(Prim.StartAngle * 100) - A1) <= 1) and
                   (Abs(Round(Prim.EndAngle * 100) - A2) <= 1) then
                    Hit := True;
            end
            else if (Kind = 'X') and (Prim.ObjectId = eTextObject) then
            begin
                if (Prim.Text = TextValue) then
                begin
                    R := Prim.BoundingRectangle;
                    if (Abs((R.Left + R.Right) div 2 - X1) <= MilsToCoord(1)) and
                       (Abs((R.Bottom + R.Top) div 2 - Y1) <= MilsToCoord(1)) then
                        Hit := True;
                end;
            end;
        end;
        if Hit then
        begin
            Result := Prim;
            Break;
        end;
        Prim := Iterator.NextPCBObject;
    end;
    Board.BoardIterator_Destroy(Iterator);
end;

// Add or remove free silkscreen graphics (the links of label blocks) in one
// undo step. Items, coordinates in mils from the board origin:
//   +T|side|x1|y1|x2|y2|width                   track
//   +A|side|cx|cy|radius|start|end|width        arc (degrees, CCW; 0 to 360 = circle)
//   +X|side|cx|cy|height|stroke|rotation|text   stroke text, box centred on cx, cy
// The same with '-' removes the matching free primitive. Every created
// primitive is then checked with Altium's silk rules.
function EditSilkGraphics(ItemsList: TStringList): String;
var
    Board           : IPCB_Board;
    Prim            : IPCB_Primitive;
    CreatedList     : TStringList;
    RemoveList      : TStringList;
    MissingArray    : TStringList;
    ViolationsArray : TStringList;
    ResultProps     : TStringList;
    Entry           : String;
    Op              : String;
    Kind            : String;
    Layer           : Integer;
    XO, YO          : Integer;
    TX, TY          : Integer;
    R               : TCoordRect;
    i               : Integer;
begin
    Board := GetBoardSafe(0);
    if (Board = nil) then
    begin
        Result := 'ERROR: No PCB document is currently active';
        Exit;
    end;
    XO := Board.XOrigin;
    YO := Board.YOrigin;
    CreatedList := TStringList.Create;
    RemoveList := TStringList.Create;
    MissingArray := TStringList.Create;
    ViolationsArray := TStringList.Create;
    ResultProps := TStringList.Create;
    try
        PCBServer.PreProcess;

        // Removals first, so they can never match what this call creates
        for i := 0 to ItemsList.Count - 1 do
        begin
            Entry := Trim(ItemsList[i]);
            if (Copy(Entry, 1, 1) = '-') then
            begin
                Entry := Copy(Entry, 2, Length(Entry) - 1);
                if (GetFieldFromPipeString(Entry, 1) = 'B') then
                    Layer := eBottomOverlay
                else
                    Layer := eTopOverlay;
                Prim := FindSilkGraphic(Board, Entry, Layer);
                if (Prim <> nil) then
                    RemoveList.AddObject(IntToStr(i), Prim)
                else
                    MissingArray.Add('"' + JSONEscapeString(Entry) + '"');
            end;
        end;
        for i := 0 to RemoveList.Count - 1 do
            Board.RemovePCBObject(RemoveList.Objects[i]);

        for i := 0 to ItemsList.Count - 1 do
        begin
            Entry := Trim(ItemsList[i]);
            Op := Copy(Entry, 1, 1);
            Entry := Copy(Entry, 2, Length(Entry) - 1);
            Kind := GetFieldFromPipeString(Entry, 0);
            if (GetFieldFromPipeString(Entry, 1) = 'B') then
                Layer := eBottomOverlay
            else
                Layer := eTopOverlay;
            Prim := nil;
            if (Op = '+') and (Kind = 'T') then
            begin
                Prim := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
                Prim.Layer := Layer;
                Prim.X1 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 2)))) + XO;
                Prim.Y1 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 3)))) + YO;
                Prim.X2 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 4)))) + XO;
                Prim.Y2 := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 5)))) + YO;
                Prim.Width := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 6))));
                Board.AddPCBObject(Prim);
                PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Prim.I_ObjectAddress);
            end
            else if (Op = '+') and (Kind = 'A') then
            begin
                Prim := PCBServer.PCBObjectFactory(eArcObject, eNoDimension, eCreate_Default);
                Prim.Layer := Layer;
                Prim.XCenter := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 2)))) + XO;
                Prim.YCenter := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 3)))) + YO;
                Prim.Radius := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 4))));
                Prim.StartAngle := SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 5)));
                Prim.EndAngle := SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 6)));
                Prim.LineWidth := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 7))));
                Board.AddPCBObject(Prim);
                PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Prim.I_ObjectAddress);
            end
            else if (Op = '+') and (Kind = 'X') then
            begin
                TX := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 2)))) + XO;
                TY := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 3)))) + YO;
                Prim := PCBServer.PCBObjectFactory(eTextObject, eNoDimension, eCreate_Default);
                Prim.Layer := Layer;
                Prim.UseTTFonts := False;
                Prim.Text := GetFieldFromPipeString(Entry, 7);
                Prim.Size := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 4))));
                Prim.Width := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 5))));
                Prim.MirrorFlag := (Layer = eBottomOverlay);
                Prim.Rotation := SafeStrToFloat(Trim(GetFieldFromPipeString(Entry, 6)));
                Prim.XLocation := TX;
                Prim.YLocation := TY;
                Board.AddPCBObject(Prim);
                PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Prim.I_ObjectAddress);
                // Centre its box on the target, then rebuild the stroke
                // geometry that batch DRC uses
                R := Prim.BoundingRectangle;
                PCBServer.SendMessageToRobots(Prim.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);
                Prim.MoveByXY(TX - (R.Left + R.Right) div 2, TY - (R.Bottom + R.Top) div 2);
                Prim.SetState_XSizeYSize;
                PCBServer.SendMessageToRobots(Prim.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);
                Prim.GraphicallyInvalidate;
            end
            else if (Op <> '-') then
                MissingArray.Add('"' + JSONEscapeString('cannot read ' + ItemsList[i]) + '"');
            if (Prim <> nil) then
                CreatedList.AddObject(IntToStr(i), Prim);
        end;

        PCBServer.PostProcess;

        // As for designators: rebuild new text geometry outside the undo group
        for i := 0 to CreatedList.Count - 1 do
        begin
            Prim := CreatedList.Objects[i];
            if (Prim.ObjectId = eTextObject) then
            begin
                Prim.BeginModify;
                Prim.SetState_XSizeYSize;
                Prim.EndModify;
            end;
        end;
        Board.ViewManager_FullUpdate;

        for i := 0 to CreatedList.Count - 1 do
            SilkGraphicViolations(Board, CreatedList.Objects[i], StrToInt(CreatedList[i]), ViolationsArray);

        AddJSONInteger(ResultProps, 'created_count', CreatedList.Count);
        AddJSONInteger(ResultProps, 'removed_count', RemoveList.Count);
        if (MissingArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(MissingArray, 'not_found'))
        else
            ResultProps.Add('"not_found": []');
        if (ViolationsArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(ViolationsArray, 'violations', 1))
        else
            ResultProps.Add('"violations": []');
        Result := BuildJSONObject(ResultProps);
    finally
        CreatedList.Free;
        RemoveList.Free;
        MissingArray.Free;
        ViolationsArray.Free;
        ResultProps.Free;
    end;
end;

// The footprint with this name in a PCB library (case-insensitive), or nil
function FindLibFootprint(PcbLib: IPCB_Library; Name: String): IPCB_LibComponent;
var
    Iter : IPCB_LibraryIterator;
    Comp : IPCB_LibComponent;
begin
    Result := nil;
    Iter := PcbLib.LibraryIterator_Create;
    Iter.SetState_FilterAll;
    Comp := Iter.FirstPCBObject;
    while (Comp <> nil) do
    begin
        if (UpperCase(Comp.Name) = UpperCase(Name)) then
        begin
            Result := Comp;
            Break;
        end;
        Comp := Iter.NextPCBObject;
    end;
    PcbLib.LibraryIterator_Destroy(Iter);
end;

// Set a pad's paste and solder mask expansion before it is added to a
// footprint. Modes are TMaskExpansionMode ints as text (0 no mask, 1 rule,
// 2 manual), expansions in mils; '' leaves that setting alone. A manual
// expansion goes through the pad cache: the PasteMaskExpansion and
// SolderMaskExpansion setters stop the script. Mode 0 (no mask) cannot be set
// on a pad by script: neither mode setter accepts it, and PasteMaskEnabled
// and tenting are not kept. The result is then a problem to report,
// otherwise ''.
function SetPadMaskExpansion(Pad: IPCB_Pad; PasteMode, PasteExp, MaskMode, MaskExp: String): String;
var
    PadCache : IDispatch;
begin
    Result := '';
    if ((PasteMode = '2') and (PasteExp <> '')) or ((MaskMode = '2') and (MaskExp <> '')) then
    begin
        PadCache := Pad.GetState_Cache;
        if (PasteMode = '2') and (PasteExp <> '') then
        begin
            PadCache.PasteMaskExpansion := MilsToCoord(SafeStrToFloat(PasteExp));
            PadCache.PasteMaskExpansionValid := eCacheManual;
        end;
        if (MaskMode = '2') and (MaskExp <> '') then
        begin
            PadCache.SolderMaskExpansion := MilsToCoord(SafeStrToFloat(MaskExp));
            PadCache.SolderMaskExpansionValid := eCacheManual;
        end;
        Pad.SetState_Cache(PadCache);
    end;
    if (PasteMode = '1') then
        Pad.PasteMaskExpansionMode := 1;
    if (MaskMode = '1') then
        Pad.SolderMaskExpansionMode := 1;
    if (PasteMode = '0') and (MaskMode = '0') then
        Result := 'paste and solder mask mode 0 (no mask) cannot be set on a pad by script; left at rule'
    else if (PasteMode = '0') then
        Result := 'paste mask mode 0 (no mask) cannot be set on a pad by script; left at rule'
    else if (MaskMode = '0') then
        Result := 'solder mask mode 0 (no mask) cannot be set on a pad by script; left at rule';
end;

// ---------------------------------------------------------------------------
// Board-level read-only queries (get_board_summary, get_component_primitives).
// Coordinates are millimetres relative to the board origin.
// ---------------------------------------------------------------------------

// Increment the counter kept for Key in two parallel lists (Keys / Counts).
// TStringList.Values is avoided on purpose: it is unreliable in DelphiScript.
procedure TallyKey(Keys: TStringList; Counts: TStringList; Key: String);
var
    Idx: Integer;
begin
    Idx := Keys.IndexOf(Key);
    if Idx < 0 then
    begin
        Keys.Add(Key);
        Counts.Add('1');
    end
    else
        Counts[Idx] := IntToStr(StrToInt(Counts[Idx]) + 1);
end;

function PrimitiveTypeName(ObjectId: Integer): String;
begin
    if ObjectId = eArcObject then Result := 'arc'
    else if ObjectId = ePadObject then Result := 'pad'
    else if ObjectId = eViaObject then Result := 'via'
    else if ObjectId = eTrackObject then Result := 'track'
    else if ObjectId = eTextObject then Result := 'text'
    else if ObjectId = eFillObject then Result := 'fill'
    else if ObjectId = eRegionObject then Result := 'region'
    else Result := 'object_' + IntToStr(ObjectId);
end;

// Millimetres rounded to 0.1 um. Coordinates are stored in mil units, so
// a metric value comes back with float noise (0.2 mm reads 0.1999996).
function RoundedMMs(Coord: Integer): Double;
begin
    Result := Round(CoordToMMs(Coord) * 10000) / 10000;
end;

// Outline, origin, dimensions, vias by hole size, component sides, primitive
// counts per layer and the free texts on both overlays.
function GetBoardSummary(ROOT_DIR: String): String;
var
    Board        : IPCB_Board;
    Outline      : IPCB_BoardOutline;
    Iterator     : IPCB_BoardIterator;
    Obj          : IPCB_Primitive;
    Comp         : IPCB_Component;
    OX, OY       : Integer;
    I, TopCount, BottomCount, ViaCount : Integer;
    ResultProps  : TStringList;
    Props        : TStringList;
    DimArray     : TStringList;
    TextArray    : TStringList;
    HoleKeys, HoleCounts   : TStringList;
    LayerKeys, LayerCounts : TStringList;
    Items        : TStringList;
    OutputLines  : TStringList;
    LayerName    : String;
begin
    Board := GetBoardSafe(0);
    if Board = Nil then
    begin
        Result := 'ERROR: No PCB document focused';
        Exit;
    end;
    OX := Board.XOrigin;
    OY := Board.YOrigin;

    ResultProps := TStringList.Create;
    DimArray := TStringList.Create;
    TextArray := TStringList.Create;
    HoleKeys := TStringList.Create;
    HoleCounts := TStringList.Create;
    LayerKeys := TStringList.Create;
    LayerCounts := TStringList.Create;
    Items := TStringList.Create;
    try
        AddJSONProperty(ResultProps, 'pcb_path', Board.FileName);
        AddJSONNumber(ResultProps, 'origin_abs_x_mm', RoundedMMs(OX));
        AddJSONNumber(ResultProps, 'origin_abs_y_mm', RoundedMMs(OY));

        Outline := Board.BoardOutline;
        Props := TStringList.Create;
        try
            AddJSONNumber(Props, 'x1_mm', RoundedMMs(Outline.BoundingRectangle.Left - OX));
            AddJSONNumber(Props, 'y1_mm', RoundedMMs(Outline.BoundingRectangle.Bottom - OY));
            AddJSONNumber(Props, 'x2_mm', RoundedMMs(Outline.BoundingRectangle.Right - OX));
            AddJSONNumber(Props, 'y2_mm', RoundedMMs(Outline.BoundingRectangle.Top - OY));
            AddJSONNumber(Props, 'width_mm', RoundedMMs(Outline.BoundingRectangle.Right - Outline.BoundingRectangle.Left));
            AddJSONNumber(Props, 'height_mm', RoundedMMs(Outline.BoundingRectangle.Top - Outline.BoundingRectangle.Bottom));
            AddJSONInteger(Props, 'vertex_count', Outline.PointCount);
            ResultProps.Add('"board_outline": ' + Trim(BuildJSONObject(Props, 1)));
        finally
            Props.Free;
        end;

        // Dimensions (cotas)
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eDimensionObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Obj := Iterator.FirstPCBObject;
        while Obj <> Nil do
        begin
            Props := TStringList.Create;
            try
                AddJSONProperty(Props, 'layer', Layer2String(Obj.Layer));
                AddJSONNumber(Props, 'x1_mm', RoundedMMs(Obj.BoundingRectangle.Left - OX));
                AddJSONNumber(Props, 'y1_mm', RoundedMMs(Obj.BoundingRectangle.Bottom - OY));
                AddJSONNumber(Props, 'x2_mm', RoundedMMs(Obj.BoundingRectangle.Right - OX));
                AddJSONNumber(Props, 'y2_mm', RoundedMMs(Obj.BoundingRectangle.Top - OY));
                DimArray.Add(BuildJSONObject(Props, 1));
            finally
                Props.Free;
            end;
            Obj := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);

        // Vias by hole size
        ViaCount := 0;
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eViaObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Obj := Iterator.FirstPCBObject;
        while Obj <> Nil do
        begin
            Inc(ViaCount);
            TallyKey(HoleKeys, HoleCounts, StringReplace(FloatToStr(RoundedMMs(Obj.HoleSize)), ',', '.', REPLACEALL));
            Obj := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);

        // Components per side
        TopCount := 0;
        BottomCount := 0;
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eComponentObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Comp := Iterator.FirstPCBObject;
        while Comp <> Nil do
        begin
            if Comp.Layer = eBottomLayer then Inc(BottomCount) else Inc(TopCount);
            Comp := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);

        // Primitive counts per layer, and free overlay texts
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject, eTextObject, eFillObject, eRegionObject, ePadObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Obj := Iterator.FirstPCBObject;
        while Obj <> Nil do
        begin
            LayerName := Layer2String(Obj.Layer);
            if Obj.InComponent then
                TallyKey(LayerKeys, LayerCounts, LayerName + '|component')
            else
                TallyKey(LayerKeys, LayerCounts, LayerName + '|free');
            if (Obj.ObjectId = eTextObject) and (not Obj.InComponent) and
               ((Obj.Layer = eTopOverlay) or (Obj.Layer = eBottomOverlay)) then
                TextArray.Add('{"layer": "' + JSONEscapeString(LayerName) + '", "text": "' + JSONEscapeString(Obj.Text) + '"}');
            Obj := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);

        ResultProps.Add(BuildJSONArray(DimArray, 'dimensions'));
        AddJSONInteger(ResultProps, 'via_count', ViaCount);
        Items.Clear;
        for I := 0 to HoleKeys.Count - 1 do
            Items.Add('{"hole_mm": ' + HoleKeys[I] + ', "count": ' + HoleCounts[I] + '}');
        ResultProps.Add(BuildJSONArray(Items, 'vias_by_hole'));
        AddJSONInteger(ResultProps, 'components_top', TopCount);
        AddJSONInteger(ResultProps, 'components_bottom', BottomCount);
        Items.Clear;
        for I := 0 to LayerKeys.Count - 1 do
            Items.Add('{"layer": "' + JSONEscapeString(GetFieldFromPipeString(LayerKeys[I], 0)) +
                '", "owner": "' + GetFieldFromPipeString(LayerKeys[I], 1) +
                '", "count": ' + LayerCounts[I] + '}');
        ResultProps.Add(BuildJSONArray(Items, 'layer_contents'));
        ResultProps.Add(BuildJSONArray(TextArray, 'overlay_texts'));

        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONObject(ResultProps);
            Result := WriteJSONToFile(OutputLines, ROOT_DIR + 'temp_board_summary.json');
        finally
            OutputLines.Free;
        end;
    finally
        ResultProps.Free;
        DimArray.Free;
        TextArray.Free;
        HoleKeys.Free;
        HoleCounts.Free;
        LayerKeys.Free;
        LayerCounts.Free;
        Items.Free;
    end;
end;

// Layer of every primitive of the given components (e.g. to check that a
// flipped fiducial has its copper and its solder-mask pad on the same side).
function GetComponentPrimitivesFromList(ROOT_DIR: String; DesignatorsList: TStringList): String;
var
    Board       : IPCB_Board;
    Iterator    : IPCB_BoardIterator;
    GroupIter   : IPCB_GroupIterator;
    Comp        : IPCB_Component;
    Prim        : IPCB_Primitive;
    OX, OY      : Integer;
    CompArray   : TStringList;
    PrimArray   : TStringList;
    CompProps   : TStringList;
    PrimProps   : TStringList;
    Missing     : TStringList;
    ResultProps : TStringList;
    OutputLines : TStringList;
    Found       : TStringList;
    I           : Integer;
begin
    Board := GetBoardSafe(0);
    if Board = Nil then
    begin
        Result := 'ERROR: No PCB document focused';
        Exit;
    end;
    OX := Board.XOrigin;
    OY := Board.YOrigin;

    CompArray := TStringList.Create;
    Found := TStringList.Create;
    Missing := TStringList.Create;
    ResultProps := TStringList.Create;
    try
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eComponentObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Comp := Iterator.FirstPCBObject;
        while Comp <> Nil do
        begin
            if DesignatorsList.IndexOf(Comp.Name.Text) >= 0 then
            begin
                Found.Add(Comp.Name.Text);
                PrimArray := TStringList.Create;
                CompProps := TStringList.Create;
                try
                    GroupIter := Comp.GroupIterator_Create;
                    GroupIter.AddFilter_ObjectSet(MkSet(ePadObject, eTrackObject, eArcObject, eFillObject, eRegionObject, eTextObject));
                    Prim := GroupIter.FirstPCBObject;
                    while Prim <> Nil do
                    begin
                        PrimProps := TStringList.Create;
                        try
                            AddJSONProperty(PrimProps, 'type', PrimitiveTypeName(Prim.ObjectId));
                            AddJSONProperty(PrimProps, 'layer', Layer2String(Prim.Layer));
                            if Prim.ObjectId = ePadObject then
                            begin
                                AddJSONProperty(PrimProps, 'name', Prim.Name);
                                AddJSONNumber(PrimProps, 'size_x_mm', RoundedMMs(Prim.TopXSize));
                                AddJSONNumber(PrimProps, 'size_y_mm', RoundedMMs(Prim.TopYSize));
                                AddJSONNumber(PrimProps, 'solder_mask_expansion_mm', RoundedMMs(Prim.SolderMaskExpansion));
                                AddJSONNumber(PrimProps, 'paste_mask_expansion_mm', RoundedMMs(Prim.PasteMaskExpansion));
                            end;
                            if Prim.ObjectId = eArcObject then
                            begin
                                AddJSONNumber(PrimProps, 'radius_mm', RoundedMMs(Prim.Radius));
                                AddJSONNumber(PrimProps, 'width_mm', RoundedMMs(Prim.LineWidth));
                            end;
                            if Prim.ObjectId = eTrackObject then
                                AddJSONNumber(PrimProps, 'width_mm', RoundedMMs(Prim.Width));
                            PrimArray.Add(BuildJSONObject(PrimProps, 2));
                        finally
                            PrimProps.Free;
                        end;
                        Prim := GroupIter.NextPCBObject;
                    end;
                    Comp.GroupIterator_Destroy(GroupIter);

                    AddJSONProperty(CompProps, 'designator', Comp.Name.Text);
                    AddJSONProperty(CompProps, 'footprint', Comp.Pattern);
                    AddJSONProperty(CompProps, 'layer', Layer2String(Comp.Layer));
                    AddJSONNumber(CompProps, 'x_mm', RoundedMMs(Comp.X - OX));
                    AddJSONNumber(CompProps, 'y_mm', RoundedMMs(Comp.Y - OY));
                    AddJSONNumber(CompProps, 'rotation', Comp.Rotation);
                    CompProps.Add(BuildJSONArray(PrimArray, 'primitives', 1));
                    CompArray.Add(BuildJSONObject(CompProps, 1));
                finally
                    PrimArray.Free;
                    CompProps.Free;
                end;
            end;
            Comp := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);

        for I := 0 to DesignatorsList.Count - 1 do
            if Found.IndexOf(DesignatorsList[I]) < 0 then
                Missing.Add('"' + JSONEscapeString(DesignatorsList[I]) + '"');

        ResultProps.Add(BuildJSONArray(CompArray, 'components'));
        ResultProps.Add(BuildJSONArray(Missing, 'missing_designators'));
        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONObject(ResultProps);
            Result := WriteJSONToFile(OutputLines, ROOT_DIR + 'temp_component_primitives.json');
        finally
            OutputLines.Free;
        end;
    finally
        CompArray.Free;
        Found.Free;
        Missing.Free;
        ResultProps.Free;
    end;
end;

// The kind of a free primitive delete_pcb_objects and modify_pcb_objects act
// on, or '' for one they leave alone: pads, anything of a component, the
// copper a polygon poured (it is the polygon's own and goes with it),
// keepouts, and anything not on a copper layer (board outline, silkscreen,
// mechanical layers). A region is copper ('region') or a polygon pour
// cutout ('cutout'); board cutouts and named regions are left alone.
function EditableKind(Prim: IPCB_Primitive): String;
var
    Copper : Boolean;
begin
    Result := '';
    if Prim.InComponent or Prim.InPolygon then Exit;
    if Prim.ObjectId = eViaObject then
    begin
        Result := 'via';
        Exit;
    end;
    if Prim.IsKeepout then Exit;
    Copper := (Prim.Layer >= eTopLayer) and (Prim.Layer <= eBottomLayer);
    case Prim.ObjectId of
        eTrackObject:  if Copper then Result := 'track';
        eArcObject:    if Copper then Result := 'arc';
        ePolyObject:   if Copper then Result := 'polygon';
        eFillObject:   if Copper then Result := 'fill';
        eRegionObject:
            begin
                if (Prim.Kind = 0) and Copper then Result := 'region'
                else if (Prim.Kind = 1) and (Copper or (Prim.Layer = eMultiLayer)) then Result := 'cutout';
            end;
    end;
end;

// The primitives matching every filter: Kinds is '|track|via|...|', NetName
// and LayerName '' for any, Area 'x1|y1|x2|y2' (internal units from the board
// origin) or '' for anywhere; an object matches the area when it lies inside.
// A via matches a layer it spans. With Designators (upper-case names), the
// group's copper as get_layout lists it: inside Area (or the group's extent
// grown by Margin) or on one of the group's own nets. Locked objects are
// left out unless IncludeLocked, and listed in Locked.
function MatchPCBObjects(Board: IPCB_Board; Kinds: String; NetName: String; Layer: Integer;
                         Area: String; Designators: TStringList; Margin: Integer; IncludeLocked: Boolean;
                         Found: TInterfaceList; Locked: TInterfaceList): Integer;
var
    Iterator : IPCB_BoardIterator;
    Prim     : IPCB_Primitive;
    Comps    : TInterfaceList;
    Local    : TStringList;
    Kind, GroupArea : String;
    R        : TCoordRect;
    X1, Y1, X2, Y2 : Integer;
    Ok, HasArea, InArea : Boolean;
begin
    HasArea := Area <> '';
    if HasArea then
    begin
        X1 := Board.XOrigin + StrToInt(GetFieldFromPipeString(Area, 0));
        Y1 := Board.YOrigin + StrToInt(GetFieldFromPipeString(Area, 1));
        X2 := Board.XOrigin + StrToInt(GetFieldFromPipeString(Area, 2));
        Y2 := Board.YOrigin + StrToInt(GetFieldFromPipeString(Area, 3));
    end;
    Local := TStringList.Create;
    Local.Sorted := True;
    Comps := TInterfaceList.Create;
    if Designators.Count > 0 then
    begin
        LayoutFindComponents(Board, Designators, Comps);
        LayoutLocalNets(Board, Designators, Local);
        if (not HasArea) and (Comps.Count > 0) then
        begin
            GroupArea := LayoutGroupArea(Comps, Margin);
            X1 := StrToInt(GetFieldFromPipeString(GroupArea, 0));
            Y1 := StrToInt(GetFieldFromPipeString(GroupArea, 1));
            X2 := StrToInt(GetFieldFromPipeString(GroupArea, 2));
            Y2 := StrToInt(GetFieldFromPipeString(GroupArea, 3));
            HasArea := True;
        end;
    end;
    Iterator := Board.BoardIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject, eViaObject, ePolyObject, eRegionObject, eFillObject));
    Iterator.AddFilter_LayerSet(AllLayers);
    Iterator.AddFilter_Method(eProcessAll);
    Prim := Iterator.FirstPCBObject;
    while Prim <> nil do
    begin
        Kind := EditableKind(Prim);
        Ok := (Kind <> '') and (Pos('|' + Kind + '|', Kinds) > 0);
        if Ok and (NetName <> '') then
            Ok := (Prim.Net <> nil) and (UpperCase(Prim.Net.Name) = UpperCase(NetName));
        if Ok and (Layer <> eNoLayer) then
        begin
            // Layer IDs are not in stack order: ask the via whether it spans it
            if Prim.ObjectId = eViaObject then
                Ok := Prim.IntersectLayer(Layer)
            else
                Ok := Prim.Layer = Layer;
        end;
        if Ok and HasArea then
        begin
            R := Prim.BoundingRectangle;
            InArea := (R.Left >= X1) and (R.Right <= X2) and (R.Bottom >= Y1) and (R.Top <= Y2);
            if Designators.Count > 0 then
                Ok := InArea or ((Prim.Net <> nil) and (Local.IndexOf(UpperCase(Prim.Net.Name)) >= 0))
            else
                Ok := InArea;
        end
        else if Ok and (Designators.Count > 0) then
            Ok := (Prim.Net <> nil) and (Local.IndexOf(UpperCase(Prim.Net.Name)) >= 0);
        if Ok then
        begin
            if (not IncludeLocked) and (not Prim.Moveable) then
                Locked.Add(Prim)
            else
                Found.Add(Prim);
        end;
        Prim := Iterator.NextPCBObject;
    end;
    Board.BoardIterator_Destroy(Iterator);
    Comps.Free;
    Local.Free;
    Result := Found.Count;
end;

// One matched object for the result: kind, net, layer, position in mils
function PCBObjectJSON(Board: IPCB_Board; Prim: IPCB_Primitive): String;
var
    Item : TStringList;
    R    : TCoordRect;
begin
    Item := TStringList.Create;
    try
        AddJSONProperty(Item, 'kind', EditableKind(Prim));
        if Prim.Net <> nil then AddJSONProperty(Item, 'net', Prim.Net.Name) else AddJSONProperty(Item, 'net', '');
        if Prim.ObjectId = eViaObject then
        begin
            AddJSONProperty(Item, 'layer', Layer2String(Prim.LowLayer) + ' - ' + Layer2String(Prim.HighLayer));
            AddJSONNumber(Item, 'x', CoordToMils(Prim.x - Board.XOrigin));
            AddJSONNumber(Item, 'y', CoordToMils(Prim.y - Board.YOrigin));
            AddJSONNumber(Item, 'diameter_mils', CoordToMils(Prim.Size));
            AddJSONNumber(Item, 'hole_mils', CoordToMils(Prim.HoleSize));
        end
        else
        begin
            AddJSONProperty(Item, 'layer', Layer2String(Prim.Layer));
            if Prim.ObjectId = eTrackObject then
            begin
                AddJSONNumber(Item, 'x1', CoordToMils(Prim.x1 - Board.XOrigin));
                AddJSONNumber(Item, 'y1', CoordToMils(Prim.y1 - Board.YOrigin));
                AddJSONNumber(Item, 'x2', CoordToMils(Prim.x2 - Board.XOrigin));
                AddJSONNumber(Item, 'y2', CoordToMils(Prim.y2 - Board.YOrigin));
                AddJSONNumber(Item, 'width_mils', CoordToMils(Prim.Width));
            end
            else
            begin
                R := Prim.BoundingRectangle;
                AddJSONNumber(Item, 'left', CoordToMils(R.Left - Board.XOrigin));
                AddJSONNumber(Item, 'bottom', CoordToMils(R.Bottom - Board.YOrigin));
                AddJSONNumber(Item, 'right', CoordToMils(R.Right - Board.XOrigin));
                AddJSONNumber(Item, 'top', CoordToMils(R.Top - Board.YOrigin));
                if Prim.ObjectId = eArcObject then AddJSONNumber(Item, 'width_mils', CoordToMils(Prim.LineWidth));
                if Prim.ObjectId = ePolyObject then AddJSONProperty(Item, 'name', Prim.Name);
            end;
        end;
        Result := BuildJSONObject(Item, 1);
    finally
        Item.Free;
    end;
end;

// delete_pcb_objects and modify_pcb_objects. Action is 'delete' or 'modify';
// with DryRun nothing changes and the matches are listed. Modify sets what is
// given: Width (tracks, arcs), ViaSize and ViaHole (vias), the net when SetNet
// ('' removes it), NewLayerName (tracks, arcs, fills, regions); -1 or ''
// leaves a value alone. All of it is one undo step.
function EditPCBObjects(Action: String; Kinds: String; NetName: String; LayerName: String; Area: String;
                        DesignatorText: String; Margin: Integer; IncludeLocked: Boolean;
                        DryRun: Boolean; Width: Integer; ViaSize: Integer; ViaHole: Integer;
                        SetNet: Boolean; NewNetName: String; NewLayerName: String): String;
var
    Board    : IPCB_Board;
    Found, Polys, Locked : TInterfaceList;
    Prim     : IPCB_Primitive;
    Layer, NewLayer, i, Changed, Skipped, BadSize, NewSize, NewHole : Integer;
    NewNet   : IPCB_Net;
    Kind     : String;
    Items, Props, LockedItems, Designators : TStringList;
    Did      : Boolean;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;
    if (NetName <> '') and (FindBoardNet(Board, NetName) = nil) then
    begin
        Result := 'ERROR: Net not found on the board: ' + NetName;
        Exit;
    end;
    Layer := eNoLayer;
    if LayerName <> '' then
    begin
        Layer := ResolveBoardLayer(Board, LayerName);
        if Layer = eNoLayer then
        begin
            Result := 'ERROR: ' + LayerName + ' is not a copper layer of this board';
            Exit;
        end;
    end;
    NewNet := nil;
    if SetNet and (NewNetName <> '') then
    begin
        NewNet := FindBoardNet(Board, NewNetName);
        if NewNet = nil then
        begin
            Result := 'ERROR: Net not found on the board: ' + NewNetName;
            Exit;
        end;
    end;
    NewLayer := eNoLayer;
    if NewLayerName <> '' then
    begin
        NewLayer := ResolveBoardLayer(Board, NewLayerName);
        if NewLayer = eNoLayer then
        begin
            Result := 'ERROR: ' + NewLayerName + ' is not a copper layer of this board';
            Exit;
        end;
    end;

    Found := TInterfaceList.Create;
    Polys := TInterfaceList.Create;
    Locked := TInterfaceList.Create;
    Items := TStringList.Create;
    Props := TStringList.Create;
    LockedItems := TStringList.Create;
    Designators := TStringList.Create;
    try
        Designators.Text := UpperCase(StringReplace(DesignatorText, ';', #13#10, REPLACEALL));
        MatchPCBObjects(Board, Kinds, NetName, Layer, Area, Designators, Margin, IncludeLocked, Found, Locked);
        for i := 0 to Found.Count - 1 do
            if i < 50 then Items.Add(PCBObjectJSON(Board, Found.Items[i]));
        for i := 0 to Locked.Count - 1 do
            if i < 20 then LockedItems.Add(PCBObjectJSON(Board, Locked.Items[i]));

        Changed := 0;
        Skipped := 0;
        BadSize := 0;
        if (not DryRun) and (Found.Count > 0) then
        begin
            // PostProcess must run whatever happens, or Altium's undo stays broken
            PCBServer.PreProcess;
            try
                for i := 0 to Found.Count - 1 do
                begin
                    Prim := Found.Items[i];
                    if Action = 'delete' then
                    begin
                        Board.RemovePCBObject(Prim);
                        PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Prim.I_ObjectAddress);
                        Changed := Changed + 1;
                    end
                    else
                    begin
                        Kind := EditableKind(Prim);
                        Did := False;
                        PCBServer.SendMessageToRobots(Prim.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);
                        if (Width >= 0) and (Kind = 'track') then begin Prim.Width := Width; Did := True; end;
                        if (Width >= 0) and (Kind = 'arc') then begin Prim.LineWidth := Width; Did := True; end;
                        if (Kind = 'via') and ((ViaSize >= 0) or (ViaHole >= 0)) then
                        begin
                            // A size given alone is checked against the via's other size
                            NewSize := Prim.Size;
                            NewHole := Prim.HoleSize;
                            if ViaSize >= 0 then NewSize := ViaSize;
                            if ViaHole >= 0 then NewHole := ViaHole;
                            if NewHole < NewSize then
                            begin
                                Prim.Size := NewSize;
                                Prim.HoleSize := NewHole;
                                Did := True;
                            end
                            else
                                BadSize := BadSize + 1;
                        end;
                        if SetNet then begin Prim.Net := NewNet; Did := True; end;
                        if (NewLayer <> eNoLayer) and ((Kind = 'track') or (Kind = 'arc') or (Kind = 'fill') or (Kind = 'region')) then
                        begin
                            Prim.Layer := NewLayer;
                            Did := True;
                        end;
                        PCBServer.SendMessageToRobots(Prim.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);
                        if Did then Changed := Changed + 1 else Skipped := Skipped + 1;
                        if Did and (Kind = 'polygon') then Polys.Add(Prim);
                    end;
                end;
                // a polygon given another net pours again for it
                for i := 0 to Polys.Count - 1 do
                    Polys.Items[i].Rebuild;
            finally
                PCBServer.PostProcess;
            end;
            Board.ViewManager_FullUpdate;
        end;

        AddJSONBoolean(Props, 'success', True);
        AddJSONProperty(Props, 'action', Action);
        AddJSONBoolean(Props, 'dry_run', DryRun);
        AddJSONInteger(Props, 'matched', Found.Count);
        if Action = 'delete' then AddJSONInteger(Props, 'deleted', Changed)
        else
        begin
            AddJSONInteger(Props, 'changed', Changed);
            AddJSONInteger(Props, 'unchanged', Skipped);
            AddJSONInteger(Props, 'vias_left_as_hole_would_not_fit', BadSize);
        end;
        if Items.Count > 0 then Props.Add(BuildJSONArray(Items, 'objects')) else Props.Add('"objects": []');
        AddJSONInteger(Props, 'locked_skipped', Locked.Count);
        if LockedItems.Count > 0 then Props.Add(BuildJSONArray(LockedItems, 'locked'));
        AddJSONProperty(Props, 'board', Board.FileName);
        Result := BuildJSONObject(Props);
    finally
        Found.Free;
        Polys.Free;
        Locked.Free;
        Items.Free;
        Props.Free;
        LockedItems.Free;
        Designators.Free;
    end;
end;

// Altium's query engine, as rule scopes use it: a rule that is added to the
// board for the length of the call, disabled, carries the expression as its
// scope, and CheckUnaryScope asks the engine about each object. The rule is
// taken off again before the call returns, and the board's modified flag is
// put back. The engine reads bare numbers in its own unit, which is not the
// board's display unit (a board shown in mil queried in mm), so it is found
// once per call by asking about a known via or track size.
//
// The PCB Filter panel's own process (PCB:RunQuery) is not used: on an
// Altium with global script projects it creates every form of every one of
// them on each query and never frees them, about a hundred window handles a
// query, until Altium runs out. This way also leaves the user's selection
// and applied filter alone.
//
// A call that is stopped half way leaves the rule on the board: the next
// query call, or query_restore, takes it off.

// Number as the query engine reads it: always a dot, whatever the locale
function QueryNumber(V: Double): String;
begin
    Result := StringReplace(FormatFloat('0.######', V), DecimalSeparator, '.', REPLACEALL);
end;

function QueryRuleName(Dummy: Integer): String;
begin
    Result := 'MCP query (temporary)';
end;

// Takes every temporary query rule off the board; how many there were
function QueryDropRules(Board: IPCB_Board): Integer;
var
    Iterator : IPCB_BoardIterator;
    Rule     : IPCB_Rule;
    Rules    : TInterfaceList;
    i        : Integer;
begin
    Rules := TInterfaceList.Create;
    try
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eRuleObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Rule := Iterator.FirstPCBObject;
        while Rule <> nil do
        begin
            if Rule.Name = QueryRuleName(0) then Rules.Add(Rule);
            Rule := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);
        Result := Rules.Count;
        if Result > 0 then
        begin
            PCBServer.PreProcess;
            for i := 0 to Rules.Count - 1 do
            begin
                Rule := Rules.Items[i];
                Board.RemovePCBObject(Rule);
                PCBServer.DestroyPCBObject(Rule);
            end;
            PCBServer.PostProcess;
        end;
    finally
        Rules.Free;
    end;
end;

// 'True' or 'False': the modified flag of the board's document ('' when the
// document is not found), and putting it back
function QueryModifiedFlag(Board: IPCB_Board): String;
var
    Doc : IServerDocument;
begin
    Result := '';
    Doc := Client.GetDocumentByPath(Board.FileName);
    if Doc <> nil then
        if Doc.Modified then Result := 'True' else Result := 'False';
end;

procedure QueryPutModifiedFlag(Board: IPCB_Board; Flag: String);
var
    Doc : IServerDocument;
begin
    if Flag = '' then Exit;
    Doc := Client.GetDocumentByPath(Board.FileName);
    if Doc <> nil then
        if Doc.Modified <> (Flag = 'True') then Doc.Modified := (Flag = 'True');
end;

// The temporary rule with Expr as its scope, on the board; nil, with
// Altium's message in Errors, when Altium does not take the expression. The
// scope is only compiled when the rule goes on the board between PreProcess
// and PostProcess: a rule that is not on the board matches everything.
function QueryAddRule(Board: IPCB_Board; Expr: String; Errors: TStringList): IPCB_Rule;
var
    Rule : IPCB_Rule;
begin
    Result := nil;
    QueryDropRules(Board);
    try
        PCBServer.PreProcess;
        Rule := PCBServer.PCBRuleFactory(eRule_MaxMinWidth);
        Rule.Name := QueryRuleName(0);
        Rule.Enabled := False;
        Rule.Scope1Expression := Expr;
        Board.AddPCBObject(Rule);
        PCBServer.PostProcess;
        Result := Rule;
    except
        Errors.Add(ExceptionMessage);
        try
            PCBServer.PostProcess;
        except
        end;
        QueryDropRules(Board);
    end;
end;

procedure QueryRemoveRule(Board: IPCB_Board; Rule: IPCB_Rule);
begin
    PCBServer.PreProcess;
    Board.RemovePCBObject(Rule);
    PCBServer.PostProcess;
    PCBServer.DestroyPCBObject(Rule);
end;

// The objects Expr matches, in Found. '' or Altium's message for an
// expression it cannot evaluate (Found is then empty). As in the PCB Filter
// panel, a polygon pour counts as matched when one of its poured regions is.
function RunBoardQuery(Board: IPCB_Board; Expr: String; Found: TInterfaceList): String;
var
    Iterator : IPCB_BoardIterator;
    Prim     : IPCB_Primitive;
    Rule     : IPCB_Rule;
    Errors   : TStringList;
    Polys    : TInterfaceList;
    Flag     : String;
    i        : Integer;
begin
    Result := '';
    Flag := QueryModifiedFlag(Board);
    Errors := TStringList.Create;
    Polys := TInterfaceList.Create;
    try
        Rule := QueryAddRule(Board, Expr, Errors);
        if Rule <> nil then
        begin
            Iterator := Board.BoardIterator_Create;
            Iterator.AddFilter_ObjectSet(MkSet(eArcObject, ePadObject, eViaObject, eTrackObject, eTextObject,
                eFillObject, eComponentObject, ePolyObject, eRegionObject, eComponentBodyObject, eDimensionObject,
                eCoordinateObject, eNetObject, eClassObject, eRuleObject, eDifferentialPairObject, eViolationObject,
                eConnectionObject, eFromToObject, eEmbeddedBoardObject, eSplitPlaneObject));
            Iterator.AddFilter_LayerSet(AllLayers);
            Iterator.AddFilter_Method(eProcessAll);
            try
                Prim := Iterator.FirstPCBObject;
                while Prim <> nil do
                begin
                    if Prim.I_ObjectAddress <> Rule.I_ObjectAddress then
                        if Rule.CheckUnaryScope(Prim) then
                        begin
                            Found.Add(Prim);
                            if Prim.ObjectId = eRegionObject then
                                if Prim.InPolygon and (Prim.Polygon <> nil) then
                                    if Polys.IndexOf(Prim.Polygon) < 0 then Polys.Add(Prim.Polygon);
                        end;
                    Prim := Iterator.NextPCBObject;
                end;
            except
                Errors.Add(ExceptionMessage);
            end;
            Board.BoardIterator_Destroy(Iterator);
            QueryRemoveRule(Board, Rule);
        end;
        if Errors.Count > 0 then
        begin
            Result := Errors[0];
            if Result = '' then Result := 'no message';
            Found.Clear;
        end
        else
            for i := 0 to Polys.Count - 1 do
                if Found.IndexOf(Polys.Items[i]) < 0 then Found.Add(Polys.Items[i]);
    finally
        Errors.Free;
        Polys.Free;
        QueryPutModifiedFlag(Board, Flag);
    end;
end;

// Whether Expr matches Prim (False too when Altium cannot evaluate it)
function QueryMatchesObject(Board: IPCB_Board; Expr: String; Prim: IPCB_Primitive): Boolean;
var
    Rule   : IPCB_Rule;
    Errors : TStringList;
    Flag   : String;
begin
    Result := False;
    Flag := QueryModifiedFlag(Board);
    Errors := TStringList.Create;
    try
        Rule := QueryAddRule(Board, Expr, Errors);
        if Rule <> nil then
        begin
            try
                Result := Rule.CheckUnaryScope(Prim);
            except
                Result := False;
            end;
            QueryRemoveRule(Board, Rule);
        end;
    finally
        Errors.Free;
        QueryPutModifiedFlag(Board, Flag);
    end;
end;

// query_restore: takes off a temporary rule that a stopped query call left
// on the board
function QueryRestore(Dummy: Integer): String;
var
    Board : IPCB_Board;
    Props : TStringList;
    Count : Integer;
    Flag  : String;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;
    Flag := QueryModifiedFlag(Board);
    Count := QueryDropRules(Board);
    // The stopped call would have put the flag back; a board that had no
    // other change is not known here, so the flag stays as Altium set it
    if Count = 0 then QueryPutModifiedFlag(Board, Flag);
    Props := TStringList.Create;
    try
        AddJSONBoolean(Props, 'success', True);
        AddJSONBoolean(Props, 'restored', Count > 0);
        AddJSONInteger(Props, 'rules_removed', Count);
        Result := BuildJSONObject(Props);
    finally
        Props.Free;
    end;
end;

// 'mm' or 'mil': how the engine reads bare numbers on this board, from a via
// hole or a track width it must find again; '' when the board has neither
function QueryUnit(Board: IPCB_Board): String;
var
    Iterator : IPCB_BoardIterator;
    Prim     : IPCB_Primitive;
    Prop, Kind : String;
    Size     : Integer;
begin
    Result := '';
    Iterator := Board.BoardIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eViaObject, eTrackObject));
    Iterator.AddFilter_LayerSet(AllLayers);
    Iterator.AddFilter_Method(eProcessAll);
    Prim := Iterator.FirstPCBObject;
    while (Prim <> nil) and (Prim.ObjectId <> eViaObject) do Prim := Iterator.NextPCBObject;
    if Prim = nil then Prim := Iterator.FirstPCBObject;
    Board.BoardIterator_Destroy(Iterator);
    if Prim = nil then Exit;
    if Prim.ObjectId = eViaObject then
    begin
        Kind := 'IsVia'; Prop := 'HoleSize'; Size := Prim.HoleSize;
    end
    else
    begin
        Kind := 'IsTrack'; Prop := 'Width'; Size := Prim.Width;
    end;
    if QueryMatchesObject(Board, Kind + ' And (' + Prop + ' > ' + QueryNumber(CoordToMMs(Size) * 0.999) +
                          ') And (' + Prop + ' < ' + QueryNumber(CoordToMMs(Size) * 1.001) + ')', Prim) then
        Result := 'mm'
    else if QueryMatchesObject(Board, Kind + ' And (' + Prop + ' > ' + QueryNumber(CoordToMils(Size) * 0.999) +
                               ') And (' + Prop + ' < ' + QueryNumber(CoordToMils(Size) * 1.001) + ')', Prim) then
        Result := 'mil';
end;

// The board's own name of a layer ('GND1' for Mid Layer 1 on a board that
// renamed it), or '' when it has none of its own. Read from the V7 layer
// stack: Prim.Layer holds V7 ids, and the V6 stack names Mechanical 17 and
// up after other layers ('Mid-Layer 16' for Mechanical 17).
function QueryBoardLayerName(Board: IPCB_Board; Layer: Integer): String;
var
    Obj : IPCB_LayerObject;
begin
    Result := '';
    try
        Obj := Board.LayerStack_V7.LayerObject_V7[Layer];
        if Obj <> nil then Result := Obj.Name;
    except
        Result := '';
    end;
    if SameText(Result, Layer2String(Layer)) then Result := '';
end;

// Generic replaced by Named where a layer name is expected: OnLayer('..')
// (ExistsOnLayer too), Layer = '..' and Layer <> '..', written as
// pcb_query.layer_arguments writes them. Other quoted text is left alone.
function QueryRenameLayer(Expr: String; Generic: String; Named: String): String;
begin
    Result := Expr;
    if (Named = '') or SameText(Named, Generic) then Exit;
    Result := StringReplace(Result, 'OnLayer(''' + Generic + ''')', 'OnLayer(''' + Named + ''')',
                            MkSet(rfReplaceAll, rfIgnoreCase));
    Result := StringReplace(Result, 'Layer = ''' + Generic + '''', 'Layer = ''' + Named + '''',
                            MkSet(rfReplaceAll, rfIgnoreCase));
    Result := StringReplace(Result, 'Layer <> ''' + Generic + '''', 'Layer <> ''' + Named + '''',
                            MkSet(rfReplaceAll, rfIgnoreCase));
end;

// The engine knows layers only by the board's names: OnLayer('Mid Layer 3')
// matches nothing on a board that calls it 'SIG/PWR'. Each generic layer
// name given as a layer is replaced by the board's name for it, mechanical
// layers past 16 included (their V6 ids stop at Mechanical 16, #32).
function QueryLayerNames(Board: IPCB_Board; Expr: String): String;
var
    L, i      : Integer;
    MechLayer : IPCB_MechanicalLayer;
begin
    Result := Expr;
    for L := eTopLayer to eMultiLayer do
        Result := QueryRenameLayer(Result, Layer2String(L), QueryBoardLayerName(Board, L));
    if Pos('MECHANICAL ', UpperCase(Result)) = 0 then Exit;
    for i := 17 to MAX_MECH_LAYERS do
    begin
        MechLayer := Board.LayerStack_V7.LayerObject_V7[ILayer.MechanicalLayer(i)];
        if MechLayer <> nil then
            Result := QueryRenameLayer(Result, 'Mechanical ' + IntToStr(i), MechLayer.Name);
    end;
end;

// Area is 'x1|y1|x2|y2' in internal units from the board origin, or '' for
// the whole board; True when the object's bounds touch it
function QueryInArea(Board: IPCB_Board; Prim: IPCB_Primitive; Area: String): Boolean;
var
    R : TCoordRect;
    X1, Y1, X2, Y2 : Integer;
begin
    Result := True;
    if Area = '' then Exit;
    X1 := Board.XOrigin + StrToInt(GetFieldFromPipeString(Area, 0));
    Y1 := Board.YOrigin + StrToInt(GetFieldFromPipeString(Area, 1));
    X2 := Board.XOrigin + StrToInt(GetFieldFromPipeString(Area, 2));
    Y2 := Board.YOrigin + StrToInt(GetFieldFromPipeString(Area, 3));
    R := Prim.BoundingRectangle;
    Result := (R.Left <= X2) and (R.Right >= X1) and (R.Bottom <= Y2) and (R.Top >= Y1);
end;

// Keeps the objects of Found inside Area
procedure QueryKeepInArea(Board: IPCB_Board; Found: TInterfaceList; Area: String);
var
    i : Integer;
begin
    if Area = '' then Exit;
    for i := Found.Count - 1 downto 0 do
        if not QueryInArea(Board, Found.Items[i], Area) then Found.Delete(i);
end;

function QueryKindName(Prim: IPCB_Primitive): String;
begin
    case Prim.ObjectId of
        eArcObject:       Result := 'arc';
        ePadObject:       Result := 'pad';
        eViaObject:       Result := 'via';
        eTrackObject:     Result := 'track';
        eTextObject:      Result := 'text';
        eFillObject:      Result := 'fill';
        eComponentObject: Result := 'component';
        ePolyObject:      Result := 'polygon';
        eRegionObject:    Result := 'region';
        eNetObject:       Result := 'net';
        eRuleObject:      Result := 'rule';
        eDimensionObject: Result := 'dimension';
    else
        Result := 'object ' + IntToStr(Prim.ObjectId);
    end;
end;

// One matched object: kind, its name (designator, pad, polygon, rule, net),
// net, layer and bounds in mils from the board origin
function QueryObjectJSON(Board: IPCB_Board; Prim: IPCB_Primitive): String;
var
    Item : TStringList;
    R    : TCoordRect;
begin
    Item := TStringList.Create;
    try
        AddJSONProperty(Item, 'kind', QueryKindName(Prim));
        case Prim.ObjectId of
            eComponentObject: AddJSONProperty(Item, 'name', Prim.Name.Text);
            ePadObject:
                begin
                    if Prim.Component <> nil then
                        AddJSONProperty(Item, 'name', Prim.Component.Name.Text + '-' + Prim.Name)
                    else
                        AddJSONProperty(Item, 'name', Prim.Name);
                end;
            ePolyObject, eRuleObject, eNetObject: AddJSONProperty(Item, 'name', Prim.Name);
        end;
        if (Prim.ObjectId <> eNetObject) and (Prim.ObjectId <> eRuleObject) and (Prim.ObjectId <> eComponentObject) then
        begin
            if Prim.Net <> nil then AddJSONProperty(Item, 'net', Prim.Net.Name) else AddJSONProperty(Item, 'net', '');
        end;
        if (Prim.ObjectId <> eNetObject) and (Prim.ObjectId <> eRuleObject) then
        begin
            if Prim.ObjectId = eViaObject then
                AddJSONProperty(Item, 'layer', Layer2String(Prim.LowLayer) + ' - ' + Layer2String(Prim.HighLayer))
            else
            begin
                AddJSONProperty(Item, 'layer', Layer2String(Prim.Layer));
                // the name the board gives it, which is what OnLayer() takes
                if QueryBoardLayerName(Board, Prim.Layer) <> '' then
                    AddJSONProperty(Item, 'layer_name', QueryBoardLayerName(Board, Prim.Layer));
            end;
            R := Prim.BoundingRectangle;
            AddJSONNumber(Item, 'left', CoordToMils(R.Left - Board.XOrigin));
            AddJSONNumber(Item, 'bottom', CoordToMils(R.Bottom - Board.YOrigin));
            AddJSONNumber(Item, 'right', CoordToMils(R.Right - Board.XOrigin));
            AddJSONNumber(Item, 'top', CoordToMils(R.Top - Board.YOrigin));
        end;
        Result := BuildJSONObject(Item, 1);
    finally
        Item.Free;
    end;
end;

// query_objects: ExprMM and ExprMil are the expression with its unit values
// written in mm and in mil; the one in the engine's unit is run. Area keeps
// the objects touching it.
function QueryObjects(ExprMM: String; ExprMil: String; Limit: Integer; Area: String): String;
var
    Board : IPCB_Board;
    Found : TInterfaceList;
    Items, Kinds, Counts, Props : TStringList;
    Units, Expr, Kind, Err : String;
    i, k, NoNet : Integer;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;
    Found := TInterfaceList.Create;
    Items := TStringList.Create;
    Kinds := TStringList.Create;
    Counts := TStringList.Create;
    Props := TStringList.Create;
    try
        Units := QueryUnit(Board);
        if Units = 'mil' then Expr := ExprMil else Expr := ExprMM;
        Expr := QueryLayerNames(Board, Expr);
        Err := RunBoardQuery(Board, Expr, Found);
        if Err <> '' then
        begin
            Result := 'ERROR: Altium could not evaluate the expression: ' + Err;
            Exit;
        end;
        QueryKeepInArea(Board, Found, Area);
        NoNet := 0;
        for i := 0 to Found.Count - 1 do
        begin
            // A copper pour that lost its net: InNet() cannot find it, and a
            // repour would pour it as dead copper
            if Found.Items[i].ObjectId = ePolyObject then
                if (Found.Items[i].Net = nil) and (Found.Items[i].Layer >= eTopLayer) and (Found.Items[i].Layer <= eBottomLayer) then NoNet := NoNet + 1;
            if i < Limit then Items.Add(QueryObjectJSON(Board, Found.Items[i]));
            Kind := QueryKindName(Found.Items[i]);
            k := Kinds.IndexOf(Kind);
            if k < 0 then
            begin
                Kinds.Add(Kind);
                Counts.Add('1');
            end
            else
                Counts[k] := IntToStr(StrToInt(Counts[k]) + 1);
        end;
        AddJSONBoolean(Props, 'success', True);
        AddJSONProperty(Props, 'expression_run', Expr);
        AddJSONProperty(Props, 'engine_unit', Units);
        AddJSONInteger(Props, 'matched', Found.Count);
        if NoNet > 0 then AddJSONInteger(Props, 'copper_polygons_without_net', NoNet);
        Item_Counts_JSON(Props, Kinds, Counts);
        if Items.Count > 0 then Props.Add(BuildJSONArray(Items, 'objects')) else Props.Add('"objects": []');
        AddJSONProperty(Props, 'board', Board.FileName);
        Result := BuildJSONObject(Props);
    finally
        Found.Free;
        Items.Free;
        Kinds.Free;
        Counts.Free;
        Props.Free;
    end;
end;

// "by_kind": {"track": 12, ...}
procedure Item_Counts_JSON(Props: TStringList; Kinds: TStringList; Counts: TStringList);
var
    i : Integer;
    S : String;
begin
    S := '';
    for i := 0 to Kinds.Count - 1 do
    begin
        if S <> '' then S := S + ', ';
        S := S + '"' + JSONEscapeString(Kinds[i]) + '": ' + Counts[i];
    end;
    Props.Add('"by_kind": {' + S + '}');
end;

// The rule kind called Name, or -1
function RuleKindByName(Name: String): Integer;
begin
    Name := LowerCase(Name);
    Result := -1;
    if Name = 'clearance' then Result := eRule_Clearance
    else if Name = 'width' then Result := eRule_MaxMinWidth
    else if Name = 'routing_via' then Result := eRule_RoutingViaStyle
    else if Name = 'hole_size' then Result := eRule_MaxMinHoleSize
    else if Name = 'polygon_connect' then Result := eRule_PolygonConnectStyle
    else if Name = 'plane_connect' then Result := eRule_PowerPlaneConnectStyle
    else if Name = 'solder_mask_expansion' then Result := eRule_SolderMaskExpansion
    else if Name = 'paste_mask_expansion' then Result := eRule_PasteMaskExpansion
    else if Name = 'short_circuit' then Result := eRule_ShortCircuit
    else if Name = 'hole_to_hole' then Result := eRule_HoleToHoleClearance
    else if Name = 'silk_to_silk' then Result := eRule_SilkToSilkClearance
    else if Name = 'silk_to_mask' then Result := eRule_SilkToSolderMaskClearance
    else if Name = 'component_clearance' then Result := eRule_ComponentClearance;
end;

// Rule kinds that apply to one object (FindDominantRuleForObject), not to a pair
function RuleKindIsUnary(Kind: Integer): Boolean;
begin
    Result := (Kind = eRule_MaxMinWidth) or (Kind = eRule_MaxMinHoleSize) or (Kind = eRule_RoutingViaStyle) or
              (Kind = eRule_SolderMaskExpansion) or (Kind = eRule_PasteMaskExpansion) or
              (Kind = eRule_PowerPlaneConnectStyle);
end;

// Rule kinds the DRC tests, so that Rule.ActualCheck says whether objects pass
function RuleKindIsChecked(Kind: Integer): Boolean;
begin
    Result := (Kind = eRule_Clearance) or (Kind = eRule_MaxMinWidth) or (Kind = eRule_MaxMinHoleSize) or
              (Kind = eRule_RoutingViaStyle) or (Kind = eRule_ShortCircuit) or
              (Kind = eRule_HoleToHoleClearance) or (Kind = eRule_SilkToSilkClearance) or
              (Kind = eRule_SilkToSolderMaskClearance) or (Kind = eRule_ComponentClearance);
end;

// which_rule: the rule of RuleName that applies to the one object ExprA
// matches, or between it and the one ExprB matches with the distance between
// them, and whether they pass it. ExprB is empty for a one-object kind.
// AreaA and AreaB keep the objects touching them.
function WhichRule(ExprAMM, ExprAMil, ExprBMM, ExprBMil, RuleName, AreaA, AreaB: String): String;
var
    Board     : IPCB_Board;
    A, B      : TInterfaceList;
    Rule      : IPCB_Rule;
    Violation : IPCB_Violation;
    Kind      : Integer;
    Unary     : Boolean;
    Units, Err : String;
    Props     : TStringList;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;
    Kind := RuleKindByName(RuleName);
    if Kind < 0 then
    begin
        Result := 'ERROR: Unknown rule kind ' + RuleName;
        Exit;
    end;
    Unary := RuleKindIsUnary(Kind);
    if Unary and (ExprBMM <> '') then
    begin
        Result := 'ERROR: ' + RuleName + ' rules apply to one object: leave object_b empty';
        Exit;
    end;
    if (not Unary) and (ExprBMM = '') then
    begin
        Result := 'ERROR: ' + RuleName + ' rules apply between two objects: give object_b';
        Exit;
    end;
    A := TInterfaceList.Create;
    B := TInterfaceList.Create;
    Props := TStringList.Create;
    try
        Units := QueryUnit(Board);
        if Units = 'mil' then Err := RunBoardQuery(Board, QueryLayerNames(Board, ExprAMil), A)
        else Err := RunBoardQuery(Board, QueryLayerNames(Board, ExprAMM), A);
        if (Err = '') and (not Unary) then
        begin
            if Units = 'mil' then Err := RunBoardQuery(Board, QueryLayerNames(Board, ExprBMil), B)
            else Err := RunBoardQuery(Board, QueryLayerNames(Board, ExprBMM), B);
        end;
        if Err <> '' then
        begin
            Result := 'ERROR: Altium could not evaluate the expression: ' + Err;
            Exit;
        end;
        QueryKeepInArea(Board, A, AreaA);
        QueryKeepInArea(Board, B, AreaB);
        if Unary and (A.Count <> 1) then
        begin
            Result := 'ERROR: The expression must match exactly one object; object_a matched ' + IntToStr(A.Count);
            Exit;
        end;
        if (not Unary) and ((A.Count <> 1) or (B.Count <> 1)) then
        begin
            Result := 'ERROR: Each expression must match exactly one object; object_a matched ' +
                      IntToStr(A.Count) + ' and object_b ' + IntToStr(B.Count);
            Exit;
        end;
        AddJSONBoolean(Props, 'success', True);
        Props.Add('"object_a": ' + QueryObjectJSON(Board, A.Items[0]));
        if Unary then
            Rule := Board.FindDominantRuleForObject(A.Items[0], Kind)
        else
        begin
            Props.Add('"object_b": ' + QueryObjectJSON(Board, B.Items[0]));
            AddJSONNumber(Props, 'distance_mils', CoordToMils(Board.PrimPrimDistance(A.Items[0], B.Items[0])));
            Rule := Board.FindDominantRuleForObjectPair(A.Items[0], B.Items[0], Kind);
        end;
        if Rule = nil then
            AddJSONProperty(Props, 'rule', '')
        else
        begin
            AddJSONProperty(Props, 'rule', Rule.Name);
            AddJSONProperty(Props, 'descriptor', Rule.Descriptor);
            AddJSONInteger(Props, 'priority', Rule.Priority);
            AddJSONBoolean(Props, 'enabled', Rule.Enabled);
            AddJSONProperty(Props, 'scope1', Rule.Scope1Expression);
            if not Unary then AddJSONProperty(Props, 'scope2', Rule.Scope2Expression);
            if Kind = eRule_Clearance then
                AddJSONNumber(Props, 'gap_mils', CoordToMils(Rule.Gap));
            // ActualCheck is the DRC's own test of one object or pair, net
            // scope and clearance matrix included: nil when they comply. A
            // pair is tested both ways round, as check_silkscreen does: a
            // rule whose two scopes differ may only see it one way round.
            if RuleKindIsChecked(Kind) then
            begin
                if Unary then
                    Violation := Rule.ActualCheck(A.Items[0], nil)
                else
                begin
                    Violation := Rule.ActualCheck(A.Items[0], B.Items[0]);
                    if Violation = nil then
                        Violation := Rule.ActualCheck(B.Items[0], A.Items[0]);
                end;
                AddJSONBoolean(Props, 'passes', Violation = nil);
            end;
        end;
        AddJSONProperty(Props, 'board', Board.FileName);
        Result := BuildJSONObject(Props);
    finally
        A.Free;
        B.Free;
        Props.Free;
    end;
end;

// Add the vias of place_vias to the focused board. Each record is
// 'x|y|diameter|hole|net|start layer|end layer', x and y in internal units
// relative to the board origin, sizes in internal units, an empty net for a
// via without one. Every net and layer is checked before anything is added,
// so a bad record adds nothing.
function CreateVias(Records: TStringList): String;
var
    Board       : IPCB_Board;
    Via         : IPCB_Via;
    Net         : IPCB_Net;
    i, Created  : Integer;
    NetName, StartName, EndName : String;
    StartLayer, EndLayer : Integer;
    ResultProps : TStringList;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;

    for i := 0 to Records.Count - 1 do
    begin
        if Trim(Records[i]) = '' then Continue;
        NetName := GetFieldFromPipeString(Records[i], 4);
        StartName := GetFieldFromPipeString(Records[i], 5);
        EndName := GetFieldFromPipeString(Records[i], 6);
        if (NetName <> '') and (FindBoardNet(Board, NetName) = nil) then
        begin
            Result := 'ERROR: Net not found on the board: ' + NetName + ' (via ' + IntToStr(i + 1) + '); nothing was added';
            Exit;
        end;
        StartLayer := ResolveBoardLayer(Board, StartName);
        EndLayer := ResolveBoardLayer(Board, EndName);
        if (StartLayer = eNoLayer) or (EndLayer = eNoLayer) or
           (StartLayer > eBottomLayer) or (EndLayer > eBottomLayer) or (StartLayer = EndLayer) then
        begin
            Result := 'ERROR: A via spans two different signal layers of the board; ' + StartName + ' to ' +
                      EndName + ' is not that (via ' + IntToStr(i + 1) + '); nothing was added';
            Exit;
        end;
    end;

    // PostProcess must run whatever happens, or Altium's undo stays broken
    Created := 0;
    PCBServer.PreProcess;
    try
        for i := 0 to Records.Count - 1 do
        begin
            if Trim(Records[i]) = '' then Continue;
            NetName := GetFieldFromPipeString(Records[i], 4);
            StartLayer := ResolveBoardLayer(Board, GetFieldFromPipeString(Records[i], 5));
            EndLayer := ResolveBoardLayer(Board, GetFieldFromPipeString(Records[i], 6));
            Via := PCBServer.PCBObjectFactory(eViaObject, eNoDimension, eCreate_Default);
            Via.X := Board.XOrigin + StrToInt(GetFieldFromPipeString(Records[i], 0));
            Via.Y := Board.YOrigin + StrToInt(GetFieldFromPipeString(Records[i], 1));
            Via.Size := StrToInt(GetFieldFromPipeString(Records[i], 2));
            Via.HoleSize := StrToInt(GetFieldFromPipeString(Records[i], 3));
            // LowLayer and HighLayer are the lower and higher layer numbers
            // (Top Layer is 1), whichever end the caller named first
            if StartLayer < EndLayer then
            begin
                Via.LowLayer := StartLayer;
                Via.HighLayer := EndLayer;
            end
            else
            begin
                Via.LowLayer := EndLayer;
                Via.HighLayer := StartLayer;
            end;
            if NetName <> '' then
            begin
                Net := FindBoardNet(Board, NetName);
                Via.Net := Net;
            end;
            Board.AddPCBObject(Via);
            PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Via.I_ObjectAddress);
            Created := Created + 1;
        end;
    finally
        PCBServer.PostProcess;
    end;
    Board.ViewManager_FullUpdate;

    ResultProps := TStringList.Create;
    try
        AddJSONBoolean(ResultProps, 'success', True);
        AddJSONInteger(ResultProps, 'created', Created);
        AddJSONProperty(ResultProps, 'board', Board.FileName);
        Result := BuildJSONObject(ResultProps);
    finally
        ResultProps.Free;
    end;
end;

// The focused board's routed copper for check_routing, one record per line
// in internal units: O|x origin|y origin, then T|layer|net|x1|y1|x2|y2|width
// for each track with a net outside components and polygon pours, A|layer|net
// for each such arc, and V|x|y|size and P|x|y|x size|y size for every via and
// pad (a corner under one is no corner). The server does the geometry: it is
// quicker in Python and can be tested there without Altium.
function GetRoutingGeometry(Dummy: Integer): String;
var
    Board    : IPCB_Board;
    Iterator : IPCB_BoardIterator;
    Prim     : IPCB_Primitive;
    Lines    : TStringList;
    NetName  : String;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;

    Lines := TStringList.Create;
    try
        Lines.Add('O|' + IntToStr(Board.XOrigin) + '|' + IntToStr(Board.YOrigin));
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject, eViaObject, ePadObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Prim := Iterator.FirstPCBObject;
        while Prim <> nil do
        begin
            NetName := '';
            if Prim.Net <> nil then NetName := Prim.Net.Name;
            if (Prim.ObjectId = eTrackObject) or (Prim.ObjectId = eArcObject) then
            begin
                if (NetName <> '') and (not Prim.InComponent) and (not Prim.InPolygon) then
                begin
                    if Prim.ObjectId = eTrackObject then
                        Lines.Add('T|' + Layer2String(Prim.Layer) + '|' + NetName + '|' +
                                  IntToStr(Prim.x1) + '|' + IntToStr(Prim.y1) + '|' +
                                  IntToStr(Prim.x2) + '|' + IntToStr(Prim.y2) + '|' + IntToStr(Prim.Width))
                    else
                        Lines.Add('A|' + Layer2String(Prim.Layer) + '|' + NetName);
                end;
            end
            else if Prim.ObjectId = eViaObject then
                Lines.Add('V|' + IntToStr(Prim.x) + '|' + IntToStr(Prim.y) + '|' + IntToStr(Prim.Size))
            else
                Lines.Add('P|' + IntToStr(Prim.x) + '|' + IntToStr(Prim.y) + '|' +
                          IntToStr(Prim.TopXSize) + '|' + IntToStr(Prim.TopYSize));
            Prim := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);
        Result := Lines.Text;
    finally
        Lines.Free;
    end;
end;

// Add the tracks of route_track to the focused board. Segments holds
// 'x1|y1|x2|y2' records in internal units relative to the board origin, as
// the server computed them, so every segment is exactly 0, 45 or 90 degrees.
function CreateRouteTracks(NetName: String; LayerName: String; Width: Integer; Segments: TStringList): String;
var
    Board       : IPCB_Board;
    Iterator    : IPCB_BoardIterator;
    Net         : IPCB_Net;
    Prim        : IPCB_Primitive;
    Track       : IPCB_Track;
    Layer       : Integer;
    i, Created  : Integer;
    ResultProps : TStringList;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;
    Layer := String2Layer(LayerName);
    if Layer = eNoLayer then
    begin
        Result := 'ERROR: Unknown layer: ' + LayerName;
        Exit;
    end;

    Net := nil;
    Iterator := Board.BoardIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eNetObject));
    Iterator.AddFilter_LayerSet(AllLayers);
    Iterator.AddFilter_Method(eProcessAll);
    Prim := Iterator.FirstPCBObject;
    while (Prim <> nil) and (Net = nil) do
    begin
        if UpperCase(Prim.Name) = UpperCase(NetName) then Net := Prim;
        Prim := Iterator.NextPCBObject;
    end;
    Board.BoardIterator_Destroy(Iterator);
    if Net = nil then
    begin
        Result := 'ERROR: Net not found on the board: ' + NetName;
        Exit;
    end;

    // PostProcess must run whatever happens, or Altium's undo stays broken
    Created := 0;
    PCBServer.PreProcess;
    try
        for i := 0 to Segments.Count - 1 do
        begin
            if Trim(Segments[i]) <> '' then
            begin
                Track := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
                Track.x1 := Board.XOrigin + StrToInt(GetFieldFromPipeString(Segments[i], 0));
                Track.y1 := Board.YOrigin + StrToInt(GetFieldFromPipeString(Segments[i], 1));
                Track.x2 := Board.XOrigin + StrToInt(GetFieldFromPipeString(Segments[i], 2));
                Track.y2 := Board.YOrigin + StrToInt(GetFieldFromPipeString(Segments[i], 3));
                Track.Width := Width;
                Track.Layer := Layer;
                Track.Net := Net;
                Board.AddPCBObject(Track);
                PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Track.I_ObjectAddress);
                Created := Created + 1;
            end;
        end;
    finally
        PCBServer.PostProcess;
    end;
    Board.ViewManager_FullUpdate;

    ResultProps := TStringList.Create;
    try
        AddJSONBoolean(ResultProps, 'success', True);
        AddJSONInteger(ResultProps, 'created', Created);
        AddJSONProperty(ResultProps, 'net', Net.Name);
        AddJSONProperty(ResultProps, 'layer', Layer2String(Layer));
        Result := BuildJSONObject(ResultProps);
    finally
        ResultProps.Free;
    end;
end;


// The 'x|y' records of an outline (internal units, relative to the board
// origin) as a contour in board coordinates
function OutlineContour(Board: IPCB_Board; Points: TStringList): IPCB_Contour;
var
    i : Integer;
begin
    Result := PCBServer.PCBContourFactory;
    for i := 0 to Points.Count - 1 do
        if Trim(Points[i]) <> '' then
            Result.AddPoint(Board.XOrigin + StrToInt(GetFieldFromPipeString(Points[i], 0)),
                            Board.YOrigin + StrToInt(GetFieldFromPipeString(Points[i], 1)));
end;

// What a polygon poured: its regions, one per separate piece of solid
// copper, or with Regions False the tracks and arcs of a hatched pour
function PolygonPourCount(Poly: IPCB_Polygon; Regions: Boolean): Integer;
var
    Iterator : IPCB_GroupIterator;
    Prim     : IPCB_Primitive;
begin
    Result := 0;
    Iterator := Poly.GroupIterator_Create;
    if Regions then
        Iterator.AddFilter_ObjectSet(MkSet(eRegionObject))
    else
        Iterator.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject));
    Prim := Iterator.FirstPCBObject;
    while Prim <> nil do
    begin
        Result := Result + 1;
        Prim := Iterator.NextPCBObject;
    end;
    Poly.GroupIterator_Destroy(Iterator);
end;

// Add a polygon pour with the outline in Points to the focused board and pour
// it. Hatch is solid, hatched_45, hatched_90 or none (outline only); TrackSize
// and Grid (internal units, 0 for Altium's default) shape a hatched pour.
function CreatePolygonPour(LayerName: String; NetName: String; PolyName: String; Hatch: String;
                           PourOverSameNet: Boolean; RemoveDead: Boolean; TrackSize: Integer;
                           Grid: Integer; Points: TStringList): String;
var
    Board  : IPCB_Board;
    Poly   : IPCB_Polygon;
    Net    : IPCB_Net;
    Seg    : TPolySegment;
    Layer, i, n : Integer;
    Props  : TStringList;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;
    Layer := ResolveBoardLayer(Board, LayerName);
    if (Layer = eNoLayer) or (Layer > eBottomLayer) then
    begin
        Result := 'ERROR: ' + LayerName + ' is not a signal layer of this board; a pour goes on one';
        Exit;
    end;
    Net := nil;
    if NetName <> '' then
    begin
        Net := FindBoardNet(Board, NetName);
        if Net = nil then
        begin
            Result := 'ERROR: Net not found on the board: ' + NetName;
            Exit;
        end;
    end;

    // PostProcess must run whatever happens, or Altium's undo stays broken
    PCBServer.PreProcess;
    try
        Poly := PCBServer.PCBObjectFactory(ePolyObject, eNoDimension, eCreate_Default);
        Poly.Layer := Layer;
        if Hatch = 'hatched_45' then Poly.PolyHatchStyle := ePolyHatch45
        else if Hatch = 'hatched_90' then Poly.PolyHatchStyle := ePolyHatch90
        else if Hatch = 'none' then Poly.PolyHatchStyle := ePolyNoHatch
        else Poly.PolyHatchStyle := ePolySolid;
        if TrackSize > 0 then Poly.TrackSize := TrackSize;
        if Grid > 0 then Poly.Grid := Grid;
        // A TPolySegment must be created with ':= TPolySegment' before its
        // fields can be written
        n := 0;
        for i := 0 to Points.Count - 1 do
            if Trim(Points[i]) <> '' then n := n + 1;
        Poly.PointCount := n;
        Seg := TPolySegment;
        Seg.Kind := ePolySegmentLine;
        n := 0;
        for i := 0 to Points.Count - 1 do
            if Trim(Points[i]) <> '' then
            begin
                Seg.vx := Board.XOrigin + StrToInt(GetFieldFromPipeString(Points[i], 0));
                Seg.vy := Board.YOrigin + StrToInt(GetFieldFromPipeString(Points[i], 1));
                Poly.Segments[n] := Seg;
                n := n + 1;
            end;
        // The closing entry: the first vertex again, as Altium keeps it (#137)
        Poly.Segments[n] := Poly.Segments[0];
        if Net <> nil then Poly.Net := Net;
        if PourOverSameNet then
            Poly.PourOver := ePolygonPourOver_SameNet
        else
            Poly.PourOver := ePolygonPourOver_None;
        Poly.RemoveDead := RemoveDead;
        if PolyName <> '' then Poly.Name := PolyName;
        Board.AddPCBObject(Poly);
        PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Poly.I_ObjectAddress);
        Poly.Rebuild;
    finally
        PCBServer.PostProcess;
    end;
    Board.ViewManager_FullUpdate;

    Props := TStringList.Create;
    try
        AddJSONBoolean(Props, 'success', True);
        AddJSONProperty(Props, 'name', Poly.Name);
        AddJSONProperty(Props, 'layer', Layer2String(Poly.Layer));
        if Net <> nil then AddJSONProperty(Props, 'net', Net.Name) else AddJSONProperty(Props, 'net', '');
        AddJSONInteger(Props, 'corners', Poly.PointCount);
        AddJSONInteger(Props, 'poured_regions', PolygonPourCount(Poly, True));
        AddJSONInteger(Props, 'hatch_tracks', PolygonPourCount(Poly, False));
        AddJSONProperty(Props, 'board', Board.FileName);
        Result := BuildJSONObject(Props);
    finally
        Props.Free;
    end;
end;

// One cutout region with the outline in Points
function AddCutoutRegion(Board: IPCB_Board; Points: TStringList; Layer: Integer; Kind: Integer): IPCB_Region;
begin
    Result := PCBServer.PCBObjectFactory(eRegionObject, eNoDimension, eCreate_Default);
    Result.SetOutlineContour(OutlineContour(Board, Points));
    Result.Layer := Layer;
    Result.Kind := Kind;
    Board.AddPCBObject(Result);
    PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Result.I_ObjectAddress);
end;

// Add a cutout with the outline in Points to the focused board, then repour
// the polygons it overlaps so their copper leaves it free. Kind 'polygon' is
// a polygon pour cutout on LayerName, or on every signal layer for 'all';
// kind 'board' cuts the board itself.
function CreateCutout(Kind: String; LayerName: String; Points: TStringList): String;
var
    Board    : IPCB_Board;
    Iterator : IPCB_BoardIterator;
    LayerIt  : IPCB_LayerObjectIterator;
    Poly     : IPCB_Polygon;
    Region   : IPCB_Region;
    Rect, PolyRect : TCoordRect;
    Layer, Created, Repoured : Integer;
    Layers, Props : TStringList;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;
    Layers := TStringList.Create;
    Props := TStringList.Create;
    try
        if Kind = 'board' then
            Layers.Add(IntToStr(eMultiLayer))
        else if UpperCase(Trim(LayerName)) = 'ALL' then
        begin
            LayerIt := Board.ElectricalLayerIterator;
            while LayerIt.Next do
                if LayerIt.LayerObject.LayerID <= eBottomLayer then
                    Layers.Add(IntToStr(LayerIt.LayerObject.LayerID));
        end
        else
        begin
            Layer := ResolveBoardLayer(Board, LayerName);
            if (Layer = eNoLayer) or (Layer > eBottomLayer) then
            begin
                Result := 'ERROR: ' + LayerName + ' is not a signal layer of this board';
                Exit;
            end;
            Layers.Add(IntToStr(Layer));
        end;

        Created := 0;
        Repoured := 0;
        // PostProcess must run whatever happens, or Altium's undo stays broken
        PCBServer.PreProcess;
        try
            for Layer := 0 to Layers.Count - 1 do
            begin
                if Kind = 'board' then
                    Region := AddCutoutRegion(Board, Points, eMultiLayer, eRegionKind_BoardCutout)
                else
                    Region := AddCutoutRegion(Board, Points, StrToInt(Layers[Layer]), eRegionKind_Cutout);
                Rect := Region.BoundingRectangle;
                Created := Created + 1;
            end;

            // Repour every polygon the cutout overlaps on its layers
            Iterator := Board.BoardIterator_Create;
            Iterator.AddFilter_ObjectSet(MkSet(ePolyObject));
            Iterator.AddFilter_LayerSet(AllLayers);
            Iterator.AddFilter_Method(eProcessAll);
            Poly := Iterator.FirstPCBObject;
            while Poly <> nil do
            begin
                PolyRect := Poly.BoundingRectangle;
                if ((Kind = 'board') or (Layers.IndexOf(IntToStr(Poly.Layer)) >= 0)) and
                   (PolyRect.Left < Rect.Right) and (Rect.Left < PolyRect.Right) and
                   (PolyRect.Bottom < Rect.Top) and (Rect.Bottom < PolyRect.Top) then
                begin
                    Poly.Rebuild;
                    Repoured := Repoured + 1;
                end;
                Poly := Iterator.NextPCBObject;
            end;
            Board.BoardIterator_Destroy(Iterator);
        finally
            PCBServer.PostProcess;
        end;
        Board.ViewManager_FullUpdate;

        AddJSONBoolean(Props, 'success', True);
        AddJSONProperty(Props, 'kind', Kind);
        AddJSONInteger(Props, 'regions', Created);
        AddJSONInteger(Props, 'polygons_repoured', Repoured);
        AddJSONProperty(Props, 'board', Board.FileName);
        Result := BuildJSONObject(Props);
    finally
        Layers.Free;
        Props.Free;
    end;
end;

// Whether Poly overlaps Area ('x1|y1|x2|y2' in internal units from the board
// origin; '' for anywhere). Overlap, not inside: a whole-board pour must be
// repoured after an edit anywhere on it.
function PolygonInArea(Board: IPCB_Board; Poly: IPCB_Polygon; Area: String): Boolean;
var
    R : TCoordRect;
    X1, Y1, X2, Y2 : Integer;
begin
    Result := True;
    if Area = '' then Exit;
    X1 := Board.XOrigin + StrToInt(GetFieldFromPipeString(Area, 0));
    Y1 := Board.YOrigin + StrToInt(GetFieldFromPipeString(Area, 1));
    X2 := Board.XOrigin + StrToInt(GetFieldFromPipeString(Area, 2));
    Y2 := Board.YOrigin + StrToInt(GetFieldFromPipeString(Area, 3));
    R := Poly.BoundingRectangle;
    Result := (R.Left < X2) and (X1 < R.Right) and (R.Bottom < Y2) and (Y1 < R.Top);
end;

// Repour the polygons of the focused board, all of them or those matching
// the filters: Names is '|NAME1|NAME2|' (any case; names need not be unique),
// NetName and LayerName a net and a signal layer, each '' for any, Area as
// for PolygonInArea. A shelved
// polygon (Poured false) is skipped unless IncludeShelved: repouring it
// unshelves it. Rebuild is what repours; PCB:PolygonActions RepourAll does
// nothing when run from a script.
function RepourPolygons(Names: String; NetName: String; LayerName: String; Area: String;
                        IncludeShelved: Boolean): String;
var
    Board    : IPCB_Board;
    Iterator : IPCB_BoardIterator;
    Poly     : IPCB_Polygon;
    Net      : IPCB_Net;
    Layer, Repoured, i : Integer;
    Done, Shelved, Item, Props, Order : TStringList;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;
    Net := nil;
    if NetName <> '' then
    begin
        Net := FindBoardNet(Board, NetName);
        if Net = nil then
        begin
            Result := 'ERROR: Net not found on the board: ' + NetName;
            Exit;
        end;
    end;
    Layer := eNoLayer;
    if LayerName <> '' then
    begin
        Layer := ResolveBoardLayer(Board, LayerName);
        if (Layer = eNoLayer) or (Layer > eBottomLayer) then
        begin
            Result := 'ERROR: ' + LayerName + ' is not a signal layer of this board';
            Exit;
        end;
    end;
    Names := UpperCase(Names);

    Done := TStringList.Create;
    Shelved := TStringList.Create;
    Item := TStringList.Create;
    Props := TStringList.Create;
    // The polygons to repour, sorted by pour index: where pours of different
    // nets overlap, the order decides which gets the copper, and Altium's own
    // Repour All goes by the Polygon Pour Order (the pour index)
    Order := TStringList.Create;
    Order.Sorted := True;
    try
        Repoured := 0;
        // PostProcess must run whatever happens, or Altium's undo stays broken
        PCBServer.PreProcess;
        try
            Iterator := Board.BoardIterator_Create;
            Iterator.AddFilter_ObjectSet(MkSet(ePolyObject));
            Iterator.AddFilter_LayerSet(AllLayers);
            Iterator.AddFilter_Method(eProcessAll);
            Poly := Iterator.FirstPCBObject;
            while Poly <> nil do
            begin
                if ((Names = '') or (Pos('|' + UpperCase(Poly.Name) + '|', Names) > 0)) and
                   ((Net = nil) or (Poly.Net = Net)) and
                   ((Layer = eNoLayer) or (Poly.Layer = Layer)) and
                   PolygonInArea(Board, Poly, Area) then
                begin
                    if (not Poly.Poured) and (not IncludeShelved) then
                        Shelved.Add('"' + JSONEscapeString(Poly.Name + ' (' + Layer2String(Poly.Layer) + ')') + '"')
                    else
                        Order.AddObject(IntToStr(1000000000 + Poly.PourIndex) + '|' + IntToStr(100000000 + Order.Count), Poly);
                end;
                Poly := Iterator.NextPCBObject;
            end;
            Board.BoardIterator_Destroy(Iterator);
            for i := 0 to Order.Count - 1 do
            begin
                Poly := Order.Objects[i];
                Poly.Rebuild;
                Repoured := Repoured + 1;
                Item.Clear;
                AddJSONProperty(Item, 'name', Poly.Name);
                AddJSONProperty(Item, 'layer', Layer2String(Poly.Layer));
                if Poly.Net <> nil then AddJSONProperty(Item, 'net', Poly.Net.Name) else AddJSONProperty(Item, 'net', '');
                AddJSONInteger(Item, 'pour_index', Poly.PourIndex);
                AddJSONInteger(Item, 'poured_regions', PolygonPourCount(Poly, True));
                AddJSONInteger(Item, 'hatch_tracks', PolygonPourCount(Poly, False));
                Done.Add(BuildJSONObject(Item, 1));
            end;
        finally
            PCBServer.PostProcess;
        end;
        Board.ViewManager_FullUpdate;

        AddJSONBoolean(Props, 'success', True);
        AddJSONInteger(Props, 'repoured', Repoured);
        if Done.Count > 0 then Props.Add(BuildJSONArray(Done, 'polygons')) else Props.Add('"polygons": []');
        if Shelved.Count > 0 then Props.Add(BuildJSONArray(Shelved, 'shelved_skipped')) else Props.Add('"shelved_skipped": []');
        AddJSONProperty(Props, 'board', Board.FileName);
        Result := BuildJSONObject(Props);
    finally
        Done.Free;
        Shelved.Free;
        Item.Free;
        Props.Free;
        Order.Free;
    end;
end;

// What each matching polygon poured, for get_pour_report: its pieces of solid
// copper (regions) and their sizes, so islands, slivers and pours with no net
// or no copper stand out. A region's Area is its outline only, holes not
// counted, so piece areas are upper bounds.
function PourReport(Names: String; NetName: String; LayerName: String; Area: String; SliverArea: Double): String;
var
    Board    : IPCB_Board;
    Iterator : IPCB_BoardIterator;
    GroupIt  : IPCB_GroupIterator;
    Poly     : IPCB_Polygon;
    Region   : IPCB_Region;
    Net      : IPCB_Net;
    Layer, Pieces, Slivers, Count : Integer;
    A, Smallest, Total : Double;
    Flags    : String;
    Items, Item, Props : TStringList;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: No PCB document is focused';
        Exit;
    end;
    Net := nil;
    if NetName <> '' then
    begin
        Net := FindBoardNet(Board, NetName);
        if Net = nil then
        begin
            Result := 'ERROR: Net not found on the board: ' + NetName;
            Exit;
        end;
    end;
    Layer := eNoLayer;
    if LayerName <> '' then
    begin
        Layer := ResolveBoardLayer(Board, LayerName);
        if (Layer = eNoLayer) or (Layer > eBottomLayer) then
        begin
            Result := 'ERROR: ' + LayerName + ' is not a signal layer of this board';
            Exit;
        end;
    end;
    Names := UpperCase(Names);
    Items := TStringList.Create;
    Item := TStringList.Create;
    Props := TStringList.Create;
    try
        Count := 0;
        Iterator := Board.BoardIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(ePolyObject));
        Iterator.AddFilter_LayerSet(AllLayers);
        Iterator.AddFilter_Method(eProcessAll);
        Poly := Iterator.FirstPCBObject;
        while Poly <> nil do
        begin
            if ((Names = '') or (Pos('|' + UpperCase(Poly.Name) + '|', Names) > 0)) and
               ((Net = nil) or (Poly.Net = Net)) and
               ((Layer = eNoLayer) or (Poly.Layer = Layer)) and
               PolygonInArea(Board, Poly, Area) then
            begin
                Count := Count + 1;
                Pieces := 0;
                Slivers := 0;
                Smallest := -1;
                Total := 0;
                GroupIt := Poly.GroupIterator_Create;
                GroupIt.AddFilter_ObjectSet(MkSet(eRegionObject));
                Region := GroupIt.FirstPCBObject;
                while Region <> nil do
                begin
                    Pieces := Pieces + 1;
                    A := Region.Area / 100000000.0;     // internal units squared -> sq mil
                    Total := Total + A;
                    if (Smallest < 0) or (A < Smallest) then Smallest := A;
                    if A < SliverArea then Slivers := Slivers + 1;
                    Region := GroupIt.NextPCBObject;
                end;
                Poly.GroupIterator_Destroy(GroupIt);

                Flags := '';
                if not Poly.Poured then Flags := Flags + '"shelved", '
                else if (Pieces = 0) and (PolygonPourCount(Poly, False) = 0) then Flags := Flags + '"no_copper", ';
                // only on copper: a pour on a mask layer has no net by nature
                if (Poly.Net = nil) and (Poly.Layer <= eBottomLayer) then Flags := Flags + '"no_net", ';
                if Pieces > 1 then Flags := Flags + '"islands", ';
                if Slivers > 0 then Flags := Flags + '"slivers", ';
                if Flags <> '' then Flags := Copy(Flags, 1, Length(Flags) - 2);

                Item.Clear;
                AddJSONProperty(Item, 'name', Poly.Name);
                AddJSONProperty(Item, 'layer', Layer2String(Poly.Layer));
                if Poly.Net <> nil then AddJSONProperty(Item, 'net', Poly.Net.Name) else AddJSONProperty(Item, 'net', '');
                AddJSONBoolean(Item, 'shelved', not Poly.Poured);
                AddJSONInteger(Item, 'pieces', Pieces);
                AddJSONInteger(Item, 'hatch_tracks', PolygonPourCount(Poly, False));
                if Pieces > 0 then
                begin
                    AddJSONNumber(Item, 'smallest_piece_sq_mils', Smallest);
                    AddJSONNumber(Item, 'copper_sq_mils', Total);
                end;
                AddJSONInteger(Item, 'slivers', Slivers);
                Item.Add('"flags": [' + Flags + ']');
                Items.Add(BuildJSONObject(Item, 1));
            end;
            Poly := Iterator.NextPCBObject;
        end;
        Board.BoardIterator_Destroy(Iterator);

        AddJSONBoolean(Props, 'success', True);
        AddJSONInteger(Props, 'polygons_checked', Count);
        if Items.Count > 0 then Props.Add(BuildJSONArray(Items, 'polygons')) else Props.Add('"polygons": []');
        AddJSONProperty(Props, 'board', Board.FileName);
        Result := BuildJSONObject(Props);
    finally
        Items.Free;
        Item.Free;
        Props.Free;
    end;
end;

// ---------------------------------------------------------------- geometry
//
// objects_in_area, clearance and drag_copper. Objects travel as '|' strings
// of integers (internal units; angles in thousandths of a degree), so no
// number depends on the Windows decimal separator. A reference names one
// object again: track|layer|x1|y1|x2|y2, arc|layer|cx|cy|r, via|x|y,
// pad|designator|name (or pad|x|y for a free pad), fill|layer|x1|y1|x2|y2,
// region|layer|left|bottom|right|top, component|designator.

// The polygon a poured region or track belongs to, or nil
function GeoParentPolygon(Prim: IPCB_Primitive): IPCB_Polygon;
begin
    Result := nil;
    if Prim.InPolygon then Result := Prim.Polygon;
end;

// A pour's copper carries no net of its own, and Altium can leave it on the
// internal Connect Layer: its polygon's net and layer are the real ones
function GeoNet(Prim: IPCB_Primitive): String;
var
    Poly : IPCB_Polygon;
begin
    Result := '';
    if Prim.Net <> nil then Result := Prim.Net.Name
    else
    begin
        Poly := GeoParentPolygon(Prim);
        if (Poly <> nil) and (Poly.Net <> nil) then Result := Poly.Net.Name;
    end;
end;

function GeoLayer(Prim: IPCB_Primitive): Integer;
var
    Poly : IPCB_Polygon;
begin
    Result := Prim.Layer;
    Poly := GeoParentPolygon(Prim);
    if Poly <> nil then Result := Poly.Layer;
end;

function GeoPolygonName(Prim: IPCB_Primitive): String;
var
    Poly : IPCB_Polygon;
begin
    Result := '';
    Poly := GeoParentPolygon(Prim);
    if Poly <> nil then Result := Poly.Name;
end;

// Does the segment A-B cross the box X1,Y1-X2,Y2 (Liang-Barsky clipping)?
function GeoSegmentHitsBox(AX, AY, BX, BY, X1, Y1, X2, Y2: Double): Boolean;
var
    T0, T1, DX, DY, P, Q, R : Double;
    I : Integer;
begin
    Result := False;
    T0 := 0;
    T1 := 1;
    DX := BX - AX;
    DY := BY - AY;
    for I := 0 to 3 do
    begin
        case I of
            0: begin P := -DX; Q := AX - X1; end;
            1: begin P := DX;  Q := X2 - AX; end;
            2: begin P := -DY; Q := AY - Y1; end;
            3: begin P := DY;  Q := Y2 - AY; end;
        end;
        if P = 0 then
        begin
            if Q < 0 then Exit;
        end
        else
        begin
            R := Q / P;
            if P < 0 then
            begin
                if R > T1 then Exit;
                if R > T0 then T0 := R;
            end
            else
            begin
                if R < T0 then Exit;
                if R < T1 then T1 := R;
            end;
        end;
    end;
    Result := True;
end;

// One contour against the box: 0 outside it, 1 the box is inside the
// contour, 2 an edge crosses the box
function GeoContourVsBox(C: IDispatch; X1, Y1, X2, Y2: Integer): Integer;
var
    I, J, N : Integer;
    CX, CY, AX, AY, BX, BY : Double;
    Inside : Boolean;
begin
    N := C.Count;
    CX := (X1 + X2) / 2;
    CY := (Y1 + Y2) / 2;
    Inside := False;
    J := N - 1;
    for I := 0 to N - 1 do
    begin
        AX := C.x(J); AY := C.y(J);
        BX := C.x(I); BY := C.y(I);
        if GeoSegmentHitsBox(AX, AY, BX, BY, X1, Y1, X2, Y2) then
        begin
            Result := 2;
            Exit;
        end;
        // Nested: DelphiScript may not short-circuit 'and', and the division
        // is only safe once the edge is known not to be horizontal
        if (BY > CY) <> (AY > CY) then
            // 1.0 *: in integers the product of two coordinate spans overflows
            if CX < 1.0 * (AX - BX) * (CY - BY) / (AY - BY) + BX then Inside := not Inside;
        J := I;
    end;
    if Inside then Result := 1 else Result := 0;
end;

// Does a region's copper (its outline less its holes) touch the box? A
// whole-board pour's bounds touch every box; its shape does not.
function GeoRegionTouchesBox(Region: IPCB_Region; X1, Y1, X2, Y2: Integer): Boolean;
var
    GP : IDispatch;
    K  : Integer;
begin
    Result := False;
    GP := Region.GeometricPolygon;
    for K := 0 to GP.Count - 1 do
        if not GP.IsHole(K) then
            if GeoContourVsBox(GP.Contour(K), X1, Y1, X2, Y2) > 0 then Result := True;
    if not Result then Exit;
    // the box wholly inside a hole touches no copper
    for K := 0 to GP.Count - 1 do
        if GP.IsHole(K) then
            if GeoContourVsBox(GP.Contour(K), X1, Y1, X2, Y2) = 1 then
            begin
                Result := False;
                Exit;
            end;
end;

// Does the object's shape touch the box? Regions and tracks are tested by
// shape, the rest by bounds (the spatial iterator's own test).
function GeoTouchesBox(Prim: IPCB_Primitive; X1, Y1, X2, Y2: Integer): Boolean;
var
    Track : IPCB_Track;
    H     : Integer;
begin
    Result := True;
    if Prim.ObjectId = eRegionObject then
        Result := GeoRegionTouchesBox(Prim, X1, Y1, X2, Y2)
    else if Prim.ObjectId = eTrackObject then
    begin
        Track := Prim;
        H := Track.Width div 2;
        Result := GeoSegmentHitsBox(Track.x1, Track.y1, Track.x2, Track.y2, X1 - H, Y1 - H, X2 + H, Y2 + H);
    end;
end;

function GeoOwner(Prim: IPCB_Primitive): String;
begin
    Result := '';
    if Prim.InComponent then
        if Prim.Component <> nil then Result := Prim.Component.Name.Text;
end;

function GeoFlag(B: Boolean): String;
begin
    if B then Result := '1' else Result := '0';
end;

// A component's comment or designator switched off is still an object on
// the board, just not shown
function GeoHidden(Prim: IPCB_Primitive): Boolean;
begin
    Result := False;
    if (Prim.ObjectId = eTextObject) and Prim.InComponent and (Prim.Component <> nil) then
    begin
        if Prim.IsComment and not Prim.Component.CommentOn then Result := True;
        if Prim.IsDesignator and not Prim.Component.NameOn then Result := True;
    end;
end;

// One object as kind|layer|net|owner|fields...
function GeoRecord(Prim: IPCB_Primitive): String;
var
    Track : IPCB_Track;
    Arc   : IPCB_Arc;
    Via   : IPCB_Via;
    Pad   : IPCB_Pad;
    Fill  : IPCB_Fill;
    Txt   : IPCB_Text;
    Comp  : IPCB_Component;
    R     : TCoordRect;
    Head  : String;
begin
    Result := '';
    Head := Layer2String(GeoLayer(Prim)) + '|' + GeoNet(Prim) + '|' + GeoOwner(Prim) + '|';
    R := Prim.BoundingRectangle;
    case Prim.ObjectId of
        eTrackObject:
        begin
            Track := Prim;
            Result := 'track|' + Head + IntToStr(Track.x1) + '|' + IntToStr(Track.y1) + '|' + IntToStr(Track.x2) +
                      '|' + IntToStr(Track.y2) + '|' + IntToStr(Track.Width) + '|' + GeoFlag(Prim.InPolygon);
        end;
        eArcObject:
        begin
            Arc := Prim;
            Result := 'arc|' + Head + IntToStr(Arc.XCenter) + '|' + IntToStr(Arc.YCenter) + '|' + IntToStr(Arc.Radius) +
                      '|' + IntToStr(Round(Arc.StartAngle * 1000)) + '|' + IntToStr(Round(Arc.EndAngle * 1000)) +
                      '|' + IntToStr(Arc.LineWidth) + '|' + GeoFlag(Prim.InPolygon);
        end;
        eViaObject:
        begin
            Via := Prim;
            Result := 'via|' + Layer2String(Via.LowLayer) + ':' + Layer2String(Via.HighLayer) + '|' + GeoNet(Prim) +
                      '||' + IntToStr(Via.x) + '|' + IntToStr(Via.y) + '|' + IntToStr(Via.Size) + '|' + IntToStr(Via.HoleSize);
        end;
        ePadObject:
        begin
            Pad := Prim;
            Result := 'pad|' + Head + IntToStr(Pad.x) + '|' + IntToStr(Pad.y) + '|' + IntToStr(Pad.TopXSize) + '|' +
                      IntToStr(Pad.TopYSize) + '|' + IntToStr(Pad.TopShape) + '|' + IntToStr(Pad.HoleSize) + '|' +
                      IntToStr(Round(Pad.Rotation * 1000)) + '|' + Pad.Name;
        end;
        eFillObject:
        begin
            Fill := Prim;
            Result := 'fill|' + Head + IntToStr(Fill.X1Location) + '|' + IntToStr(Fill.Y1Location) + '|' +
                      IntToStr(Fill.X2Location) + '|' + IntToStr(Fill.Y2Location) + '|' + IntToStr(Round(Fill.Rotation * 1000));
        end;
        eRegionObject:
            Result := 'region|' + Head + IntToStr(R.Left) + '|' + IntToStr(R.Bottom) + '|' + IntToStr(R.Right) + '|' +
                      IntToStr(R.Top) + '|' + GeoFlag(Prim.InPolygon) + '|' + GeoPolygonName(Prim);
        ePolyObject:
            Result := 'polygon|' + Head + IntToStr(R.Left) + '|' + IntToStr(R.Bottom) + '|' + IntToStr(R.Right) + '|' +
                      IntToStr(R.Top);
        eTextObject:
        begin
            Txt := Prim;
            Result := 'text|' + Head + IntToStr(Txt.XLocation) + '|' + IntToStr(Txt.YLocation) + '|' + IntToStr(Txt.Size) +
                      '|' + IntToStr(Round(Txt.Rotation * 1000)) + '|' + GeoFlag(GeoHidden(Prim)) + '|' + Txt.Text;
        end;
        eComponentObject:
        begin
            Comp := Prim;
            Result := 'component|' + Layer2String(Comp.Layer) + '||' + Comp.Name.Text + '|' + IntToStr(Comp.x) + '|' +
                      IntToStr(Comp.y) + '|' + IntToStr(Round(Comp.Rotation * 1000)) + '|' + IntToStr(R.Left) + '|' +
                      IntToStr(R.Bottom) + '|' + IntToStr(R.Right) + '|' + IntToStr(R.Top) + '|' + Comp.Pattern;
        end;
    end;
end;

function GeoKindSet(Kinds: String): TObjectSet;
begin
    Result := MkSet();
    if (Kinds = '') or (Pos('|track|', Kinds) > 0) then Result := SetUnion(Result, MkSet(eTrackObject));
    if (Kinds = '') or (Pos('|arc|', Kinds) > 0) then Result := SetUnion(Result, MkSet(eArcObject));
    if (Kinds = '') or (Pos('|via|', Kinds) > 0) then Result := SetUnion(Result, MkSet(eViaObject));
    if (Kinds = '') or (Pos('|pad|', Kinds) > 0) then Result := SetUnion(Result, MkSet(ePadObject));
    if (Kinds = '') or (Pos('|fill|', Kinds) > 0) then Result := SetUnion(Result, MkSet(eFillObject));
    if (Kinds = '') or (Pos('|region|', Kinds) > 0) then Result := SetUnion(Result, MkSet(eRegionObject));
    if (Kinds = '') or (Pos('|polygon|', Kinds) > 0) then Result := SetUnion(Result, MkSet(ePolyObject));
    if (Kinds = '') or (Pos('|text|', Kinds) > 0) then Result := SetUnion(Result, MkSet(eTextObject));
    if (Kinds = '') or (Pos('|component|', Kinds) > 0) then Result := SetUnion(Result, MkSet(eComponentObject));
end;

// Does a polygon's outline (its vertices; an arc edge counts as its chord)
// touch the box: an edge crossing it, or the box inside?
function GeoOutlineTouchesBox(Poly: IPCB_Polygon; X1, Y1, X2, Y2: Integer): Boolean;
var
    I, J, N : Integer;
    CX, CY, AX, AY, BX, BY : Double;
    Inside : Boolean;
begin
    Result := False;
    N := Poly.PointCount;
    CX := (X1 + X2) / 2;
    CY := (Y1 + Y2) / 2;
    Inside := False;
    J := N - 1;
    for I := 0 to N - 1 do
    begin
        AX := Poly.Segments[J].vx; AY := Poly.Segments[J].vy;
        BX := Poly.Segments[I].vx; BY := Poly.Segments[I].vy;
        if GeoSegmentHitsBox(AX, AY, BX, BY, X1, Y1, X2, Y2) then
        begin
            Result := True;
            Exit;
        end;
        if (BY > CY) <> (AY > CY) then
            // 1.0 *: in integers the product of two coordinate spans overflows
            if CX < 1.0 * (AX - BX) * (CY - BY) / (AY - BY) + BX then Inside := not Inside;
        J := I;
    end;
    Result := Inside;
end;

// Does a polygon reach the box by its shape? Where it poured regions, one of
// them must reach it (a board-sized pour's bounds touch every box); with no
// regions (shelved, not poured or hatched) its outline must.
function GeoPolygonTouchesBox(Poly: IPCB_Polygon; X1, Y1, X2, Y2: Integer): Boolean;
var
    GroupIt : IPCB_GroupIterator;
    Region  : IPCB_Region;
    HasRegions : Boolean;
begin
    Result := False;
    HasRegions := False;
    GroupIt := Poly.GroupIterator_Create;
    GroupIt.AddFilter_ObjectSet(MkSet(eRegionObject));
    Region := GroupIt.FirstPCBObject;
    while (Region <> nil) and not Result do
    begin
        HasRegions := True;
        if GeoRegionTouchesBox(Region, X1, Y1, X2, Y2) then Result := True;
        Region := GroupIt.NextPCBObject;
    end;
    Poly.GroupIterator_Destroy(GroupIt);
    if not HasRegions then Result := GeoOutlineTouchesBox(Poly, X1, Y1, X2, Y2);
end;

// Adds Prim's record Rec to Items unless Prim is listed already (by its
// handle: the spatial iterator can return an object twice, while two
// identical objects are two). Complete goes False once Items holds Limit
// records, and the search stops there.
procedure GeoCollect(Prim: IPCB_Primitive; Rec: String; PlainTail: String; Items, Seen: TStringList;
                     Limit: Integer; var Total: Integer; var Complete: Boolean);
var
    Key : String;
begin
    if Rec = '' then Exit;
    Key := IntToStr(Prim.I_ObjectAddress);
    if Seen.IndexOf(Key) >= 0 then Exit;
    Seen.Add(Key);
    Total := Total + 1;
    // PlainTail is text of digits and separators only (a region's contours,
    // which can be megabytes): it needs no escaping, and escaping reads
    // every character
    Items.Add('"' + JSONEscapeString(Rec) + PlainTail + '"');
    if Items.Count >= Limit then Complete := False;
end;

// Components whose bounds touch the box and polygons whose shape does, of
// the kinds in Kinds: the spatial iterator never returns these two kinds
procedure GeoAddGroups(Board: IPCB_Board; X1, Y1, X2, Y2: Integer; Kinds: String; Limit: Integer;
                       Items, Seen: TStringList; var Total: Integer; var Complete: Boolean);
var
    It   : IPCB_BoardIterator;
    Prim : IPCB_Primitive;
    R    : TCoordRect;
    Wanted : TObjectSet;
begin
    Wanted := MkSet();
    if (Kinds = '') or (Pos('|component|', Kinds) > 0) then Wanted := SetUnion(Wanted, MkSet(eComponentObject));
    if (Kinds = '') or (Pos('|polygon|', Kinds) > 0) then Wanted := SetUnion(Wanted, MkSet(ePolyObject));
    if Wanted = MkSet() then Exit;
    It := Board.BoardIterator_Create;
    It.AddFilter_ObjectSet(Wanted);
    It.AddFilter_LayerSet(AllLayers);
    It.AddFilter_Method(eProcessAll);
    Prim := It.FirstPCBObject;
    while (Prim <> nil) and Complete do
    begin
        R := Prim.BoundingRectangle;
        if (R.Left <= X2) and (R.Right >= X1) and (R.Bottom <= Y2) and (R.Top >= Y1) then
            if (Prim.ObjectId <> ePolyObject) or GeoPolygonTouchesBox(Prim, X1, Y1, X2, Y2) then
                GeoCollect(Prim, GeoRecord(Prim), '', Items, Seen, Limit, Total, Complete);
        Prim := It.NextPCBObject;
    end;
    Board.BoardIterator_Destroy(It);
end;

// A region's outline for drawing: its contours joined by '~', each 's:' (solid)
// or 'h:' (hole) followed by x,y points joined by ';'. Each contour is
// fetched once and its points are joined through a string list: fetching
// the contour again for every point and adding to one string point by point
// took minutes on a board with large pours.
function GeoContours(Region: IPCB_Region): String;
var
    GP, C  : IDispatch;
    K, I, N : Integer;
    Part   : String;
    Points : TStringList;
begin
    Result := '';
    Points := TStringList.Create;
    try
        GP := Region.GeometricPolygon;
        for K := 0 to GP.Count - 1 do
        begin
            C := GP.Contour(K);
            N := C.Count;
            Points.Clear;
            for I := 0 to N - 1 do
                Points.Add(IntToStr(C.x(I)) + ',' + IntToStr(C.y(I)));
            // the list's text is its lines, each ended by a line break
            Part := StringReplace(Points.Text, #13#10, ';', REPLACEALL);
            if (Length(Part) > 0) and (Copy(Part, Length(Part), 1) = ';') then
                Part := Copy(Part, 1, Length(Part) - 1);
            if GP.IsHole(K) then Part := 'h:' + Part else Part := 's:' + Part;
            if K > 0 then Result := Result + '~';
            Result := Result + Part;
        end;
    finally
        Points.Free;
    end;
end;

// The board outline: vx,vy,kind(0 line, 1 arc),cx,cy,radius,angle1,angle2
// per segment (angles in thousandths of a degree), joined by ';'
function GeoOutline(Board: IPCB_Board): String;
var
    I   : Integer;
    Seg : TPolySegment;
    Props : TStringList;
    Text : String;
begin
    Text := '';
    for I := 0 to Board.BoardOutline.PointCount - 1 do
    begin
        Seg := Board.BoardOutline.Segments[I];
        if I > 0 then Text := Text + ';';
        Text := Text + IntToStr(Seg.vx) + ',' + IntToStr(Seg.vy) + ',' + IntToStr(Seg.Kind) + ',' +
                IntToStr(Seg.cx) + ',' + IntToStr(Seg.cy) + ',' + IntToStr(Seg.Radius) + ',' +
                IntToStr(Round(Seg.Angle1 * 1000)) + ',' + IntToStr(Round(Seg.Angle2 * 1000));
    end;
    Props := TStringList.Create;
    try
        AddJSONProperty(Props, 'board_path', Board.FileName);
        AddJSONInteger(Props, 'origin_x', Board.XOrigin);
        AddJSONInteger(Props, 'origin_y', Board.YOrigin);
        AddJSONProperty(Props, 'outline', Text);
        Result := BuildJSONObject(Props);
    finally
        Props.Free;
    end;
end;

// Objects touching the box X1,Y1-X2,Y2 (internal units) of the kinds in
// Kinds ('|track|via|', or '' for all), at most Limit: the search stops
// there and complete is false. Switched-off designators and comments only
// with IncludeHidden. copper_layers names the board's copper layers top to
// bottom, so the server knows which layers a blind via spans.
function ObjectsInArea(Board: IPCB_Board; X1, Y1, X2, Y2: Integer; Kinds: String; Limit: Integer;
                       Shapes, IncludeHidden: Boolean): String;
var
    It    : IPCB_SpatialIterator;
    Prim  : IPCB_Primitive;
    LayerIt : IPCB_LayerObjectIterator;
    Items, Props, Stack, Seen : TStringList;
    Rec, Tail : String;
    Total : Integer;
    Complete : Boolean;
begin
    Items := TStringList.Create;
    Props := TStringList.Create;
    Stack := TStringList.Create;
    Seen := TStringList.Create;
    Seen.Sorted := True;
    try
        LayerIt := Board.ElectricalLayerIterator;
        while LayerIt.Next do
            Stack.Add('"' + JSONEscapeString(Layer2String(LayerIt.LayerObject.LayerID)) + '"');
        Total := 0;
        Complete := Limit > 0;
        It := Board.SpatialIterator_Create;
        It.AddFilter_ObjectSet(GeoKindSet(Kinds));
        It.AddFilter_LayerSet(AllLayers);
        It.AddFilter_Area(X1, Y1, X2, Y2);
        Prim := It.FirstPCBObject;
        while (Prim <> nil) and Complete do
        begin
            Rec := '';
            Tail := '';
            if GeoTouchesBox(Prim, X1, Y1, X2, Y2) and (IncludeHidden or not GeoHidden(Prim)) then
                Rec := GeoRecord(Prim);
            // For drawing: the outline of a region, not just its bounds
            if Shapes and (Rec <> '') and (Prim.ObjectId = eRegionObject) then
                Tail := '|' + GeoContours(Prim);
            GeoCollect(Prim, Rec, Tail, Items, Seen, Limit, Total, Complete);
            Prim := It.NextPCBObject;
        end;
        Board.SpatialIterator_Destroy(It);
        if Complete then GeoAddGroups(Board, X1, Y1, X2, Y2, Kinds, Limit, Items, Seen, Total, Complete);
        AddJSONProperty(Props, 'board_path', Board.FileName);
        AddJSONInteger(Props, 'origin_x', Board.XOrigin);
        AddJSONInteger(Props, 'origin_y', Board.YOrigin);
        AddJSONInteger(Props, 'total', Total);
        AddJSONBoolean(Props, 'complete', Complete);
        Props.Add(BuildJSONArray(Stack, 'copper_layers'));
        Props.Add(BuildJSONArray(Items, 'objects'));
        Result := BuildJSONObject(Props);
    finally
        Items.Free;
        Props.Free;
        Stack.Free;
        Seen.Free;
    end;
end;

// The pad Name of the component Designator, or nil
function GeoComponentPad(Board: IPCB_Board; Designator, Name: String): IPCB_Pad;
var
    Comp : IPCB_Component;
    GI   : IPCB_GroupIterator;
    Pad  : IPCB_Pad;
begin
    Result := nil;
    Comp := Board.GetPcbComponentByRefDes(Designator);
    if Comp = nil then Exit;
    GI := Comp.GroupIterator_Create;
    GI.AddFilter_ObjectSet(MkSet(ePadObject));
    Pad := GI.FirstPCBObject;
    while (Pad <> nil) and (Result = nil) do
    begin
        if SameText(Pad.Name, Name) then Result := Pad;
        Pad := GI.NextPCBObject;
    end;
    Comp.GroupIterator_Destroy(GI);
end;

// Everything in S from field Index on, '|' included
function GeoFieldsFrom(S: String; Index: Integer): String;
var
    I, N : Integer;
begin
    Result := '';
    N := 0;
    for I := 1 to Length(S) do
        if S[I] = '|' then
        begin
            N := N + 1;
            if N = Index then
            begin
                Result := Copy(S, I + 1, Length(S) - I);
                Exit;
            end;
        end;
end;

// The object a reference names (see the top of this section), or nil
function GeoFind(Board: IPCB_Board; Ref: String): IPCB_Primitive;
var
    Kind, LayerName : String;
    It   : IPCB_SpatialIterator;
    Prim : IPCB_Primitive;
    Track : IPCB_Track;
    Arc  : IPCB_Arc;
    Via  : IPCB_Via;
    Pad  : IPCB_Pad;
    Fill : IPCB_Fill;
    R    : TCoordRect;
    A, B, C, D, M : Integer;
    ObjSet : TObjectSet;
    TextWanted : String;
begin
    Result := nil;
    Kind := GetFieldFromPipeString(Ref, 0);
    if Kind = 'component' then
    begin
        Result := Board.GetPcbComponentByRefDes(GetFieldFromPipeString(Ref, 1));
        Exit;
    end;
    if (Kind = 'pad') and (StrToIntDef(GetFieldFromPipeString(Ref, 1), -1) = -1) then
    begin
        Result := GeoComponentPad(Board, GetFieldFromPipeString(Ref, 1), GetFieldFromPipeString(Ref, 2));
        Exit;
    end;
    if (Kind = 'via') or (Kind = 'pad') then
    begin
        A := StrToInt(GetFieldFromPipeString(Ref, 1));
        B := StrToInt(GetFieldFromPipeString(Ref, 2));
        C := A;
        D := B;
        LayerName := '';
    end
    else
    begin
        LayerName := GetFieldFromPipeString(Ref, 1);
        A := StrToInt(GetFieldFromPipeString(Ref, 2));
        B := StrToInt(GetFieldFromPipeString(Ref, 3));
        C := StrToIntDef(GetFieldFromPipeString(Ref, 4), A);
        D := StrToIntDef(GetFieldFromPipeString(Ref, 5), B);
    end;
    // A text ref ends in the text itself (which may hold '|'): two texts at
    // one point are told apart by it
    TextWanted := '';
    if Kind = 'text' then
    begin
        C := A;
        D := B;
        TextWanted := GeoFieldsFrom(Ref, 4);
    end;
    if Kind = 'track' then ObjSet := MkSet(eTrackObject)
    else if Kind = 'arc' then ObjSet := MkSet(eArcObject)
    else if Kind = 'via' then ObjSet := MkSet(eViaObject)
    else if Kind = 'pad' then ObjSet := MkSet(ePadObject)
    else if Kind = 'fill' then ObjSet := MkSet(eFillObject)
    else if Kind = 'region' then ObjSet := MkSet(eRegionObject)
    else if Kind = 'text' then ObjSet := MkSet(eTextObject)
    else Exit;
    M := 10;
    It := Board.SpatialIterator_Create;
    It.AddFilter_ObjectSet(ObjSet);
    It.AddFilter_LayerSet(AllLayers);
    It.AddFilter_Area(Min(A, C) - M, Min(B, D) - M, Max(A, C) + M, Max(B, D) + M);
    Prim := It.FirstPCBObject;
    while (Prim <> nil) and (Result = nil) do
    begin
        if (LayerName = '') or SameText(Layer2String(GeoLayer(Prim)), LayerName) then
        begin
            if Kind = 'track' then
            begin
                Track := Prim;
                if ((Track.x1 = A) and (Track.y1 = B) and (Track.x2 = C) and (Track.y2 = D)) or
                   ((Track.x1 = C) and (Track.y1 = D) and (Track.x2 = A) and (Track.y2 = B)) then Result := Prim;
            end
            else if Kind = 'arc' then
            begin
                Arc := Prim;
                if (Arc.XCenter = A) and (Arc.YCenter = B) and (Arc.Radius = C) then Result := Prim;
            end
            else if Kind = 'via' then
            begin
                Via := Prim;
                if (Via.x = A) and (Via.y = B) then Result := Prim;
            end
            else if Kind = 'pad' then
            begin
                Pad := Prim;
                if (Pad.x = A) and (Pad.y = B) then Result := Prim;
            end
            else if Kind = 'fill' then
            begin
                Fill := Prim;
                if (Fill.X1Location = A) and (Fill.Y1Location = B) and (Fill.X2Location = C) and
                   (Fill.Y2Location = D) then Result := Prim;
            end
            else if Kind = 'region' then
            begin
                R := Prim.BoundingRectangle;
                if (R.Left = A) and (R.Bottom = B) and (R.Right = C) and (R.Top = D) then Result := Prim;
            end
            else if Kind = 'text' then
            begin
                if (Prim.XLocation = A) and (Prim.YLocation = B) and (Prim.Text = TextWanted) then Result := Prim;
            end;
        end;
        Prim := It.NextPCBObject;
    end;
    Board.SpatialIterator_Destroy(It);
end;

// Distance between two referenced objects, and the clearance rule between them
function GeoClearance(Board: IPCB_Board; RefA, RefB: String): String;
var
    A, B  : IPCB_Primitive;
    Rule  : IPCB_Rule;
    Props : TStringList;
begin
    A := GeoFind(Board, RefA);
    B := GeoFind(Board, RefB);
    if A = nil then begin Result := 'ERROR: object not found: ' + RefA; Exit; end;
    if B = nil then begin Result := 'ERROR: object not found: ' + RefB; Exit; end;
    Props := TStringList.Create;
    try
        AddJSONProperty(Props, 'a', GeoRecord(A));
        AddJSONProperty(Props, 'b', GeoRecord(B));
        AddJSONInteger(Props, 'distance', Board.PrimPrimDistance(A, B));
        Rule := Board.FindDominantRuleForObjectPair(A, B, eRule_Clearance);
        if Rule <> nil then
        begin
            AddJSONProperty(Props, 'rule', Rule.Name);
            AddJSONInteger(Props, 'rule_gap', Rule.Gap);
            AddJSONBoolean(Props, 'rule_violated', Rule.ActualCheck(A, B) <> nil);
        end;
        Result := BuildJSONObject(Props);
    finally
        Props.Free;
    end;
end;

// The copper layers Via spans, as '|id|id|' for GeoAttached
function GeoViaLayers(Board: IPCB_Board; Via: IPCB_Primitive): String;
var
    LayerIt : IPCB_LayerObjectIterator;
begin
    Result := '|';
    LayerIt := Board.ElectricalLayerIterator;
    while LayerIt.Next do
        if Via.IntersectLayer(LayerIt.LayerObject.LayerID) then
            Result := Result + IntToStr(LayerIt.LayerObject.LayerID) + '|';
end;

// True when Prim is on one of Layers ('|id|id|', or '' for every layer): a
// via when it spans one of them, a Multi Layer pad always
function GeoOnLayers(Board: IPCB_Board; Prim: IPCB_Primitive; Layers: String): Boolean;
var
    LayerIt : IPCB_LayerObjectIterator;
begin
    Result := (Layers = '') or (Prim.Layer = eMultiLayer);
    if Result then Exit;
    if Prim.ObjectId = eViaObject then
    begin
        LayerIt := Board.ElectricalLayerIterator;
        while LayerIt.Next do
            if (Pos('|' + IntToStr(LayerIt.LayerObject.LayerID) + '|', Layers) > 0) and
               Prim.IntersectLayer(LayerIt.LayerObject.LayerID) then Result := True;
    end
    else
        Result := Pos('|' + IntToStr(Prim.Layer) + '|', Layers) > 0;
end;

function GeoListHas(List: TInterfaceList; Prim: IPCB_Primitive): Boolean;
var
    I : Integer;
    Other : IPCB_Primitive;
begin
    Result := False;
    for I := 0 to List.Count - 1 do
    begin
        Other := List[I];
        if Other.I_ObjectAddress = Prim.I_ObjectAddress then Result := True;
    end;
end;

// Distance from PX,PY to the segment X1,Y1-X2,Y2
function GeoSegmentDistance(X1, Y1, X2, Y2, PX, PY: Integer): Double;
var
    DX, DY, L2, T : Double;
begin
    // + 0.0: DelphiScript keeps integer arithmetic otherwise (the declared
    // types are not enforced), and the squares of board coordinates
    // overflow 32 bits: every track longer than about 4.6 mil came out as
    // a point
    DX := X2 - X1 + 0.0;
    DY := Y2 - Y1 + 0.0;
    L2 := DX * DX + DY * DY;
    T := 0;
    if L2 > 0 then T := ((PX - X1) * DX + (PY - Y1) * DY) / L2;
    if T < 0 then T := 0;
    if T > 1 then T := 1;
    Result := Sqrt(Sqr(X1 + T * DX - PX) + Sqr(Y1 + T * DY - PY));
end;

// True when PX,PY lies on the copper of the track X1,Y1-X2,Y2 of Width but
// at neither of its ends: a T-junction
function GeoPartway(X1, Y1, X2, Y2, Width, PX, PY, Tol: Integer): Boolean;
begin
    Result := (GeoSegmentDistance(X1, Y1, X2, Y2, PX, PY) <= Width / 2) and
              not ((Abs(X1 - PX) <= Tol) and (Abs(Y1 - PY) <= Tol)) and
              not ((Abs(X2 - PX) <= Tol) and (Abs(Y2 - PY) <= Tol));
end;

// What sits at X,Y (internal units), for a drag by DX,DY: track ends on a
// layer in Layers ('|id|id|', or '' for every layer) go into Tracks with the
// end in EndNos ('1' or '2'), vias not yet in Vias into Vias; an arc ending
// there, a pad under it or a track of the same net running through it (a
// T-junction the moved point would leave) is named in Blocker, since none of
// them can follow. Skip is the object being moved.
procedure GeoAttached(Board: IPCB_Board; X, Y, DX, DY: Integer; Layers: String; Skip: IPCB_Primitive;
                      Tracks: TInterfaceList; EndNos: TStringList; Vias: TInterfaceList; var Blocker: String);
var
    It    : IPCB_SpatialIterator;
    Prim  : IPCB_Primitive;
    Track : IPCB_Track;
    Arc   : IPCB_Arc;
    R     : TCoordRect;
    Tol   : Integer;
begin
    Tol := 100;
    It := Board.SpatialIterator_Create;
    It.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject, eViaObject, ePadObject));
    It.AddFilter_LayerSet(AllLayers);
    It.AddFilter_Area(X - Tol, Y - Tol, X + Tol, Y + Tol);
    Prim := It.FirstPCBObject;
    while Prim <> nil do
    begin
        if (Prim.I_ObjectAddress <> Skip.I_ObjectAddress) and not Prim.InPolygon and
           GeoOnLayers(Board, Prim, Layers) then
        begin
            if Prim.ObjectId = eTrackObject then
            begin
                Track := Prim;
                if (Abs(Track.x1 - X) <= Tol) and (Abs(Track.y1 - Y) <= Tol) then
                begin
                    Tracks.Add(Track);
                    EndNos.Add('1');
                end
                else if (Abs(Track.x2 - X) <= Tol) and (Abs(Track.y2 - Y) <= Tol) then
                begin
                    Tracks.Add(Track);
                    EndNos.Add('2');
                end
                // A point sliding along the track stays on it
                else if (GeoNet(Track) = GeoNet(Skip)) and
                        GeoPartway(Track.x1, Track.y1, Track.x2, Track.y2, Track.Width, X, Y, Tol) and
                        (GeoSegmentDistance(Track.x1, Track.y1, Track.x2, Track.y2, X + DX, Y + DY) > Track.Width / 2) then
                    Blocker := 'a track (' + Layer2String(Track.Layer) + ', ' + GeoNet(Track) +
                               ') runs through a moved point and would be left behind';
            end
            else if Prim.ObjectId = eViaObject then
            begin
                if (Abs(Prim.x - X) <= Tol) and (Abs(Prim.y - Y) <= Tol) and not GeoListHas(Vias, Prim) then
                    Vias.Add(Prim);
            end
            else if Prim.ObjectId = eArcObject then
            begin
                Arc := Prim;
                if ((Abs(Arc.StartX - X) <= Tol) and (Abs(Arc.StartY - Y) <= Tol)) or
                   ((Abs(Arc.EndX - X) <= Tol) and (Abs(Arc.EndY - Y) <= Tol)) then
                    Blocker := 'an arc (' + Layer2String(Prim.Layer) + ') ends at a moved point and cannot follow';
            end
            else if Prim.ObjectId = ePadObject then
            begin
                R := Prim.BoundingRectangle;
                if (X >= R.Left) and (X <= R.Right) and (Y >= R.Bottom) and (Y <= R.Top) then
                    Blocker := 'pad ' + GeoOwner(Prim) + '-' + Prim.Name + ' lies under a moved point and cannot follow';
            end;
        end;
        Prim := It.NextPCBObject;
    end;
    Board.SpatialIterator_Destroy(It);
end;

// Blocker names Prim when it is locked: a drag would move it anyway
procedure GeoCheckLocked(Prim: IPCB_Primitive; var Blocker: String);
begin
    if not Prim.Moveable then
    begin
        if Prim.ObjectId = eViaObject then
            Blocker := 'a locked via (' + GeoNet(Prim) + ') would move'
        else
            Blocker := 'a locked track (' + Layer2String(Prim.Layer) + ', ' + GeoNet(Prim) + ') would move';
    end;
end;

// True when PX,PY lies partway along Track and is off it once Track runs
// NX1,NY1-NX2,NY2 (a point the move slides along the track stays on it)
function GeoTeeBreaks(Track: IPCB_Track; NX1, NY1, NX2, NY2, PX, PY: Integer): Boolean;
begin
    Result := GeoPartway(Track.x1, Track.y1, Track.x2, Track.y2, Track.Width, PX, PY, 100) and
              (GeoSegmentDistance(NX1, NY1, NX2, NY2, PX, PY) > Track.Width / 2);
end;

// Blocker names copper of Track's net whose end (or centre, for a via or a
// pad) lies partway along Track and is off it once Track runs NX1,NY1-NX2,NY2:
// a T-junction the drag would break. Copper in Tracks and Vias moves anyway.
procedure GeoCheckTees(Board: IPCB_Board; Track: IPCB_Track; NX1, NY1, NX2, NY2: Integer;
                       Tracks, Vias: TInterfaceList; var Blocker: String);
var
    It    : IPCB_SpatialIterator;
    Prim  : IPCB_Primitive;
    Other : IPCB_Track;
    Arc   : IPCB_Arc;
    R     : TCoordRect;
    Kind  : String;
begin
    R := Track.BoundingRectangle;
    It := Board.SpatialIterator_Create;
    It.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject, eViaObject, ePadObject));
    It.AddFilter_LayerSet(AllLayers);
    It.AddFilter_Area(R.Left, R.Bottom, R.Right, R.Top);
    Prim := It.FirstPCBObject;
    while Prim <> nil do
    begin
        Kind := '';
        if (Prim.I_ObjectAddress <> Track.I_ObjectAddress) and not Prim.InPolygon and
           (GeoNet(Prim) = GeoNet(Track)) and not GeoListHas(Tracks, Prim) and not GeoListHas(Vias, Prim) then
        begin
            if Prim.ObjectId = eTrackObject then
            begin
                Other := Prim;
                if (Other.Layer = Track.Layer) and (GeoTeeBreaks(Track, NX1, NY1, NX2, NY2, Other.x1, Other.y1) or
                                                GeoTeeBreaks(Track, NX1, NY1, NX2, NY2, Other.x2, Other.y2)) then
                    Kind := 'a track (' + Layer2String(Other.Layer) + ', ' + GeoNet(Other) + ') ends';
            end
            else if Prim.ObjectId = eArcObject then
            begin
                Arc := Prim;
                if (Arc.Layer = Track.Layer) and (GeoTeeBreaks(Track, NX1, NY1, NX2, NY2, Arc.StartX, Arc.StartY) or
                                              GeoTeeBreaks(Track, NX1, NY1, NX2, NY2, Arc.EndX, Arc.EndY)) then
                    Kind := 'an arc (' + Layer2String(Arc.Layer) + ', ' + GeoNet(Arc) + ') ends';
            end
            else if Prim.ObjectId = eViaObject then
            begin
                if Prim.IntersectLayer(Track.Layer) and GeoTeeBreaks(Track, NX1, NY1, NX2, NY2, Prim.x, Prim.y) then
                    Kind := 'a via (' + GeoNet(Prim) + ') sits';
            end
            else if Prim.ObjectId = ePadObject then
            begin
                if ((Prim.Layer = Track.Layer) or (Prim.Layer = eMultiLayer)) and GeoTeeBreaks(Track, NX1, NY1, NX2, NY2, Prim.x, Prim.y) then
                    Kind := 'pad ' + GeoOwner(Prim) + '-' + Prim.Name + ' sits';
            end;
        end;
        if Kind <> '' then
            Blocker := Kind + ' partway along a moved track (' + Layer2String(Track.Layer) + ', ' + GeoNet(Track) +
                       ') and would be left behind';
        Prim := It.NextPCBObject;
    end;
    Board.SpatialIterator_Destroy(It);
end;

procedure GeoBeginModify(Prim: IPCB_Primitive);
begin
    PCBServer.SendMessageToRobots(Prim.I_ObjectAddress, c_Broadcast, PCBM_BeginModify, c_NoEventData);
end;

procedure GeoEndModify(Prim: IPCB_Primitive);
begin
    PCBServer.SendMessageToRobots(Prim.I_ObjectAddress, c_Broadcast, PCBM_EndModify, c_NoEventData);
    Prim.GraphicallyInvalidate;
end;

// Drag a via, or a track segment, by DX,DY and keep its copper connected:
// track ends at a moved point follow, and a via at a moved end of a track
// moves too, with the tracks on the other layers it spans. Refused when an
// arc ends at a moved point, a pad lies under one, copper of the same net
// meets a moving track partway along it (a T-junction) or any of that copper
// is locked. With DryRun nothing changes.
function DragCopper(Board: IPCB_Board; Ref: String; DX, DY: Integer; DryRun: Boolean): String;
var
    Obj    : IPCB_Primitive;
    Track, OtherTrack : IPCB_Track;
    Via, OtherVia : IPCB_Via;
    Tracks, Vias, PointVias : TInterfaceList;
    EndNos, Moved, Stretched, Props : TStringList;
    Blocker : String;
    I, J, K, PX, PY : Integer;
    NX1, NY1, NX2, NY2 : Integer;
begin
    Obj := GeoFind(Board, Ref);
    if Obj = nil then begin Result := 'ERROR: object not found: ' + Ref; Exit; end;
    if (Obj.ObjectId <> eViaObject) and (Obj.ObjectId <> eTrackObject) then
    begin
        Result := 'ERROR: only a via or a track can be dragged';
        Exit;
    end;
    if Obj.InPolygon then begin Result := 'ERROR: that is part of a polygon pour'; Exit; end;
    Tracks := TInterfaceList.Create;
    Vias := TInterfaceList.Create;
    PointVias := TInterfaceList.Create;
    EndNos := TStringList.Create;
    Moved := TStringList.Create;
    Stretched := TStringList.Create;
    Props := TStringList.Create;
    try
        Blocker := '';
        if Obj.ObjectId = eViaObject then
        begin
            // A via stacked at the same point moves along, with the tracks
            // on the layers each of them spans (a blind via only its own)
            Vias.Add(Obj);
            I := 0;
            while I < Vias.Count do
            begin
                GeoAttached(Board, Obj.x, Obj.y, DX, DY, GeoViaLayers(Board, Vias[I]), Vias[I], Tracks, EndNos,
                            Vias, Blocker);
                I := I + 1;
            end;
        end
        else
        begin
            Track := Obj;
            for K := 1 to 2 do
            begin
                if K = 1 then begin PX := Track.x1; PY := Track.y1; end
                else begin PX := Track.x2; PY := Track.y2; end;
                // A via at this end moves along, so its tracks on the layers
                // it spans follow
                PointVias.Clear;
                GeoAttached(Board, PX, PY, DX, DY, '|' + IntToStr(Track.Layer) + '|', Obj, Tracks, EndNos, PointVias,
                            Blocker);
                I := 0;
                while I < PointVias.Count do
                begin
                    if not GeoListHas(Vias, PointVias[I]) then Vias.Add(PointVias[I]);
                    GeoAttached(Board, PX, PY, DX, DY, GeoViaLayers(Board, PointVias[I]), PointVias[I], Tracks, EndNos,
                                PointVias, Blocker);
                    I := I + 1;
                end;
            end;
        end;
        // The dragged track, and anything found twice, counts once. By
        // I_ObjectAddress: a track counted twice would move twice as far.
        for I := Tracks.Count - 1 downto 0 do
        begin
            Track := Tracks[I];
            if Track.I_ObjectAddress = Obj.I_ObjectAddress then
            begin
                Tracks.Delete(I);
                EndNos.Delete(I);
                Continue;
            end;
            for J := 0 to I - 1 do
            begin
                OtherTrack := Tracks[J];
                if (Track.I_ObjectAddress = OtherTrack.I_ObjectAddress) and (EndNos[I] = EndNos[J]) then
                begin
                    Tracks.Delete(I);
                    EndNos.Delete(I);
                    Break;
                end;
            end;
        end;
        for I := Vias.Count - 1 downto 1 do
        begin
            Via := Vias[I];
            for J := 0 to I - 1 do
            begin
                OtherVia := Vias[J];
                if Via.I_ObjectAddress = OtherVia.I_ObjectAddress then
                begin
                    Vias.Delete(I);
                    Break;
                end;
            end;
        end;
        // Copper of the same net joined partway along a track that moves
        // stays put: refuse rather than leave it unconnected
        if Obj.ObjectId = eTrackObject then
        begin
            Track := Obj;
            GeoCheckTees(Board, Track, Track.x1 + DX, Track.y1 + DY, Track.x2 + DX, Track.y2 + DY, Tracks, Vias,
                         Blocker);
        end;
        for I := 0 to Tracks.Count - 1 do
        begin
            Track := Tracks[I];
            NX1 := Track.x1;
            NY1 := Track.y1;
            NX2 := Track.x2;
            NY2 := Track.y2;
            // A track between two moved points moves whole
            for J := 0 to Tracks.Count - 1 do
            begin
                OtherTrack := Tracks[J];
                if OtherTrack.I_ObjectAddress = Track.I_ObjectAddress then
                begin
                    if EndNos[J] = '1' then begin NX1 := NX1 + DX; NY1 := NY1 + DY; end
                    else begin NX2 := NX2 + DX; NY2 := NY2 + DY; end;
                end;
            end;
            GeoCheckTees(Board, Track, NX1, NY1, NX2, NY2, Tracks, Vias, Blocker);
        end;
        // Locked copper stays put: refuse rather than move it
        GeoCheckLocked(Obj, Blocker);
        for I := 0 to Vias.Count - 1 do
            GeoCheckLocked(Vias[I], Blocker);
        for I := 0 to Tracks.Count - 1 do
            GeoCheckLocked(Tracks[I], Blocker);
        if (Blocker <> '') and not DryRun then
        begin
            Result := 'ERROR: not dragged: ' + Blocker;
            Exit;
        end;
        if not DryRun then PCBServer.PreProcess;
        try
            if Obj.ObjectId = eTrackObject then
            begin
                Track := Obj;
                if not DryRun then
                begin
                    GeoBeginModify(Track);
                    Track.x1 := Track.x1 + DX;
                    Track.y1 := Track.y1 + DY;
                    Track.x2 := Track.x2 + DX;
                    Track.y2 := Track.y2 + DY;
                    GeoEndModify(Track);
                end;
                Moved.Add('"' + JSONEscapeString(GeoRecord(Track)) + '"');
            end;
            for I := 0 to Vias.Count - 1 do
            begin
                Via := Vias[I];
                if not DryRun then
                begin
                    GeoBeginModify(Via);
                    Via.x := Via.x + DX;
                    Via.y := Via.y + DY;
                    GeoEndModify(Via);
                end;
                Moved.Add('"' + JSONEscapeString(GeoRecord(Via)) + '"');
            end;
            for I := 0 to Tracks.Count - 1 do
            begin
                Track := Tracks[I];
                if not DryRun then
                begin
                    GeoBeginModify(Track);
                    if EndNos[I] = '1' then
                    begin
                        Track.x1 := Track.x1 + DX;
                        Track.y1 := Track.y1 + DY;
                    end
                    else
                    begin
                        Track.x2 := Track.x2 + DX;
                        Track.y2 := Track.y2 + DY;
                    end;
                    GeoEndModify(Track);
                end;
                Stretched.Add('"' + JSONEscapeString(EndNos[I] + '|' + GeoRecord(Track)) + '"');
            end;
        finally
            if not DryRun then PCBServer.PostProcess;
        end;
        if not DryRun then Board.ViewManager_FullUpdate;
        AddJSONBoolean(Props, 'dry_run', DryRun);
        AddJSONProperty(Props, 'blocker', Blocker);
        AddJSONInteger(Props, 'origin_x', Board.XOrigin);
        AddJSONInteger(Props, 'origin_y', Board.YOrigin);
        Props.Add(BuildJSONArray(Moved, 'moved'));
        Props.Add(BuildJSONArray(Stretched, 'stretched'));
        Result := BuildJSONObject(Props);
    finally
        Tracks.Free;
        Vias.Free;
        PointVias.Free;
        EndNos.Free;
        Moved.Free;
        Stretched.Free;
        Props.Free;
    end;
end;

// ---------------------------------------------------------------- object DRC
// The board's own rules run on chosen objects only: each object's
// width / hole rule, and the clearance, short-circuit and hole-to-hole
// rules against every object near it. Rule.ActualCheck is the test the
// batch DRC uses for one object or pair; it returns nil when they comply.

function GeoRuleKindName(Kind: Integer): String;
begin
    case Kind of
        eRule_Clearance:            Result := 'clearance';
        eRule_ShortCircuit:         Result := 'short_circuit';
        eRule_HoleToHoleClearance:  Result := 'hole_to_hole';
        eRule_MaxMinWidth:          Result := 'width';
        eRule_MaxMinHoleSize:       Result := 'hole_size';
    else
        Result := IntToStr(Kind);
    end;
end;

// How far to look for neighbours by default: twice the largest Gap of the
// board's enabled clearance and hole-to-hole rules, plus 10 mil. A rule's
// per-object table (track to pad, ...) can exceed its Gap and is not read
// here; the caller's margin covers a larger entry.
function GeoLargestGap(Board: IPCB_Board): Integer;
var
    It   : IPCB_BoardIterator;
    Rule : IPCB_Rule;
    Gap  : Integer;
begin
    Gap := 0;
    It := Board.BoardIterator_Create;
    It.AddFilter_ObjectSet(MkSet(eRuleObject));
    It.AddFilter_LayerSet(AllLayers);
    It.AddFilter_Method(eProcessAll);
    Rule := It.FirstPCBObject;
    while Rule <> nil do
    begin
        if Rule.Enabled and ((Rule.RuleKind = eRule_Clearance) or (Rule.RuleKind = eRule_HoleToHoleClearance)) then
            if Rule.Gap > Gap then Gap := Rule.Gap;
        Rule := It.NextPCBObject;
    end;
    Board.BoardIterator_Destroy(It);
    Result := 2 * Gap + MilsToCoord(10);
end;

// Copper: a via, a Multi Layer pad, or an object on a signal layer or
// internal plane (pour copper by its polygon's layer). Overlay, mask and
// mechanical objects are not checked.
function GeoOnCopper(Prim: IPCB_Primitive): Boolean;
var
    L : Integer;
begin
    L := GeoLayer(Prim);
    Result := (Prim.ObjectId = eViaObject) or (L = eMultiLayer) or ((L >= eTopLayer) and (L <= eBottomLayer)) or
              ((L >= eInternalPlane1) and (L <= eInternalPlane16));
end;

function GeoHasHole(Prim: IPCB_Primitive): Boolean;
begin
    Result := False;
    if Prim.ObjectId = eViaObject then Result := True
    else if Prim.ObjectId = ePadObject then Result := Prim.HoleSize > 0;
end;

// Pour copper with no net of its own, on the net of Other: a pair the rule
// may judge as two nets (to be confirmed in Altium), so it is flagged
function GeoSameNetPour(Pour, Other: IPCB_Primitive): Boolean;
begin
    Result := False;
    if Pour.InPolygon then
        if Pour.Net = nil then
            if GeoNet(Pour) <> '' then
                Result := SameText(GeoNet(Pour), GeoNet(Other));
end;

// Copper a polygon poured: its regions, or a hatched pour's tracks and arcs
function GeoIsPourCopper(Prim: IPCB_Primitive): Boolean;
begin
    Result := False;
    if Prim <> nil then
        Result := Prim.InPolygon and ((Prim.ObjectId = eRegionObject) or (Prim.ObjectId = eTrackObject) or
                                      (Prim.ObjectId = eArcObject));
end;

procedure GeoAddViolation(Board: IPCB_Board; Items: TStringList; Rule: IPCB_Rule; A, B: IPCB_Primitive;
                          var Hard: Integer);
var
    Item : TStringList;
begin
    // a hit on pour copper goes away with a repour; the rest are hard
    if not (GeoIsPourCopper(A) or GeoIsPourCopper(B)) then Hard := Hard + 1;
    Item := TStringList.Create;
    try
        AddJSONProperty(Item, 'rule', Rule.Name);
        AddJSONProperty(Item, 'kind', GeoRuleKindName(Rule.RuleKind));
        AddJSONProperty(Item, 'a', GeoRecord(A));
        if B <> nil then
        begin
            AddJSONProperty(Item, 'b', GeoRecord(B));
            AddJSONInteger(Item, 'distance', Board.PrimPrimDistance(A, B));
            if GeoSameNetPour(A, B) or GeoSameNetPour(B, A) then AddJSONBoolean(Item, 'same_net_pour', True);
        end;
        if Rule.RuleKind = eRule_Clearance then AddJSONInteger(Item, 'gap', Rule.Gap);
        AddJSONProperty(Item, 'descriptor', Rule.Descriptor);
        Items.Add(BuildJSONObject(Item, 1));
    finally
        Item.Free;
    end;
end;

// Checks Objects against what lies within Margin of them; Items gets one
// JSON object per violation, Hard counts those not against pour copper
procedure GeoCheckObjects(Board: IPCB_Board; Objects: TInterfaceList; Items: TStringList; Margin: Integer;
                          var Pairs: Integer; var Hard: Integer);
var
    A, B  : IPCB_Primitive;
    Rule  : IPCB_Rule;
    It    : IPCB_SpatialIterator;
    R     : TCoordRect;
    i, k, Kind : Integer;
    Seen  : TStringList;
    Key   : String;
begin
    Seen := TStringList.Create;
    try
        Seen.Sorted := True;
        for i := 0 to Objects.Count - 1 do
        begin
            A := Objects.Items[i];
            // the object's own rules
            for k := 0 to 1 do
            begin
                Kind := -1;
                if (k = 0) and ((A.ObjectId = eTrackObject) or (A.ObjectId = eArcObject)) and GeoOnCopper(A) then
                    Kind := eRule_MaxMinWidth;
                if (k = 1) and GeoHasHole(A) then Kind := eRule_MaxMinHoleSize;
                if Kind >= 0 then
                begin
                    Rule := Board.FindDominantRuleForObject(A, Kind);
                    if (Rule <> nil) and Rule.Enabled then
                        if Rule.ActualCheck(A, nil) <> nil then GeoAddViolation(Board, Items, Rule, A, nil, Hard);
                end;
            end;
            // against what is near it
            R := A.BoundingRectangle;
            It := Board.SpatialIterator_Create;
            It.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject, eViaObject, ePadObject, eFillObject, eRegionObject));
            It.AddFilter_LayerSet(AllLayers);
            It.AddFilter_Area(R.Left - Margin, R.Bottom - Margin, R.Right + Margin, R.Top + Margin);
            B := It.FirstPCBObject;
            while B <> nil do
            begin
                if (B.I_ObjectAddress <> A.I_ObjectAddress) and GeoOnCopper(B) then
                begin
                    // each pair once, also when both objects were asked for
                    if A.I_ObjectAddress < B.I_ObjectAddress then
                        Key := IntToStr(A.I_ObjectAddress) + '-' + IntToStr(B.I_ObjectAddress)
                    else
                        Key := IntToStr(B.I_ObjectAddress) + '-' + IntToStr(A.I_ObjectAddress);
                    if Seen.IndexOf(Key) < 0 then
                    begin
                        Seen.Add(Key);
                        Pairs := Pairs + 1;
                        for k := 0 to 2 do
                        begin
                            if k = 0 then Kind := eRule_Clearance
                            else if k = 1 then Kind := eRule_ShortCircuit
                            else Kind := eRule_HoleToHoleClearance;
                            if (Kind <> eRule_HoleToHoleClearance) or (GeoHasHole(A) and GeoHasHole(B)) then
                            begin
                                Rule := Board.FindDominantRuleForObjectPair(A, B, Kind);
                                if (Rule <> nil) and Rule.Enabled then
                                    if Rule.ActualCheck(A, B) <> nil then GeoAddViolation(Board, Items, Rule, A, B, Hard);
                            end;
                        end;
                    end;
                end;
                B := It.NextPCBObject;
            end;
            Board.SpatialIterator_Destroy(It);
        end;
    finally
        Seen.Free;
    end;
end;

// check: Refs ('~'-separated refs) and/or the box X1..Y2 (all copper in it;
// a ref also in the box counts once); at most Limit objects from the box.
// Neighbours are looked for within Margin, or by default (Margin < 0)
// GeoLargestGap.
function GeoCheck(Board: IPCB_Board; Refs: String; HasBox: Boolean; X1, Y1, X2, Y2, Limit, Margin: Integer): String;
var
    Objects : TInterfaceList;
    Items, Props, Missing, RefList : TStringList;
    Prim : IPCB_Primitive;
    It   : IPCB_SpatialIterator;
    Ref  : String;
    i, Pairs, Total, FromRefs, Hard : Integer;
begin
    Objects := TInterfaceList.Create;
    Items := TStringList.Create;
    Props := TStringList.Create;
    Missing := TStringList.Create;
    RefList := TStringList.Create;
    try
        RefList.Text := StringReplace(Refs, '~', #13#10, REPLACEALL);
        for i := 0 to RefList.Count - 1 do
        begin
            Ref := Trim(RefList[i]);
            if Ref = '' then Continue;
            Prim := GeoFind(Board, Ref);
            if Prim = nil then Missing.Add('"' + JSONEscapeString(Ref) + '"')
            else if not GeoListHas(Objects, Prim) then Objects.Add(Prim);
        end;
        Total := Objects.Count;
        FromRefs := Objects.Count;
        if HasBox then
        begin
            It := Board.SpatialIterator_Create;
            It.AddFilter_ObjectSet(MkSet(eTrackObject, eArcObject, eViaObject, ePadObject, eFillObject));
            It.AddFilter_LayerSet(AllLayers);
            It.AddFilter_Area(X1, Y1, X2, Y2);
            Prim := It.FirstPCBObject;
            while Prim <> nil do
            begin
                // a ref in the box is checked once, with the refs
                if GeoTouchesBox(Prim, X1, Y1, X2, Y2) and GeoOnCopper(Prim) and not GeoListHas(Objects, Prim) then
                begin
                    Total := Total + 1;
                    if Objects.Count - FromRefs < Limit then Objects.Add(Prim);
                end;
                Prim := It.NextPCBObject;
            end;
            Board.SpatialIterator_Destroy(It);
        end;
        Pairs := 0;
        Hard := 0;
        if Objects.Count = 0 then Margin := 0
        else
        begin
            if Margin < 0 then Margin := GeoLargestGap(Board) + MilsToCoord(1);
            GeoCheckObjects(Board, Objects, Items, Margin, Pairs, Hard);
        end;
        AddJSONProperty(Props, 'board_path', Board.FileName);
        AddJSONInteger(Props, 'origin_x', Board.XOrigin);
        AddJSONInteger(Props, 'origin_y', Board.YOrigin);
        AddJSONInteger(Props, 'objects_checked', Objects.Count);
        AddJSONInteger(Props, 'objects_found', Total);
        AddJSONInteger(Props, 'pairs_checked', Pairs);
        AddJSONInteger(Props, 'search_margin', Margin);
        Props.Add(BuildJSONArray(Missing, 'not_found'));
        Props.Add(BuildJSONArray(Items, 'violations'));
        Result := BuildJSONObject(Props);
    finally
        Objects.Free;
        Items.Free;
        Props.Free;
        Missing.Free;
        RefList.Free;
    end;
end;

// ---------------------------------------------------------------- route
// route_path's Altium side: where pins are, and adding a planned route's
// tracks and vias in one undo step, sized by the rules when no size is
// given, then checked with GeoCheckObjects.

// locate: Refs ('~'-separated) as kind|x|y|layer|through_hole|net each, in
// order ('' when not found). through_hole is 1 for a pad or via on the Multi
// Layer (reachable on any copper layer), told by its layer id, not its name.
// Pads, vias and components only: they have one point, and the other kinds
// have no x and y to read.
function GeoLocate(Board: IPCB_Board; Refs: String): String;
var
    List, Items, Props : TStringList;
    Prim : IPCB_Primitive;
    Comp : IPCB_Component;
    i    : Integer;
    Kind, Rec : String;
begin
    List := TStringList.Create;
    Items := TStringList.Create;
    Props := TStringList.Create;
    try
        List.Text := StringReplace(Refs, '~', #13#10, REPLACEALL);
        for i := 0 to List.Count - 1 do
        begin
            Rec := '';
            Kind := GetFieldFromPipeString(Trim(List[i]), 0);
            Prim := nil;
            if (Kind = 'pad') or (Kind = 'via') or (Kind = 'component') then
                Prim := GeoFind(Board, Trim(List[i]));
            if Prim <> nil then
            begin
                if (Prim.ObjectId = eViaObject) or (Prim.ObjectId = ePadObject) then
                begin
                    if Prim.ObjectId = eViaObject then Kind := 'via|' else Kind := 'pad|';
                    Rec := Kind + IntToStr(Prim.x - Board.XOrigin) + '|' + IntToStr(Prim.y - Board.YOrigin) + '|' +
                           Layer2String(Prim.Layer) + '|' + GeoFlag(Prim.Layer = eMultiLayer) + '|' + GeoNet(Prim);
                end
                else if Prim.ObjectId = eComponentObject then
                begin
                    Comp := Prim;
                    Rec := 'component|' + IntToStr(Comp.x - Board.XOrigin) + '|' + IntToStr(Comp.y - Board.YOrigin) +
                           '||0|';
                end;
            end;
            Items.Add('"' + JSONEscapeString(Rec) + '"');
        end;
        AddJSONProperty(Props, 'board_path', Board.FileName);
        Props.Add(BuildJSONArray(Items, 'located'));
        Result := BuildJSONObject(Props);
    finally
        List.Free;
        Items.Free;
        Props.Free;
    end;
end;

// route: Tracks 'layer|x1|y1|x2|y2' and Vias 'x|y|layer|layer' per
// '~'-separated item (internal units from the origin). Width, ViaSize,
// ViaHole 0: from the rules. The net and every layer are checked before
// anything is added, so a bad item adds nothing. With Undo, a route that
// breaks a rule (other than against pour copper) is taken off again before
// the undo step closes: nothing of it is left, and Ctrl+Z cannot bring it
// back.
function GeoRoute(Board: IPCB_Board; NetName, Tracks, Vias, Layers: String; Width, ViaSize, ViaHole: Integer;
                  Check, Undo: Boolean): String;
var
    Net    : IPCB_Net;
    TrackList, ViaList, LayerList, Items, Made, Props : TStringList;
    Created : TInterfaceList;
    Track  : IPCB_Track;
    Via    : IPCB_Via;
    Rule   : IPCB_Rule;
    Prim   : IPCB_Primitive;
    i, Pairs, L, LowL, HighL, Hard : Integer;
    Removed : Boolean;
    Bad    : String;
    BadVia, SizeFrom, HoleFrom, WasModified : String;
    AskedSize, AskedHole : Integer;
begin
    Net := FindBoardNet(Board, NetName);
    if Net = nil then
    begin
        Result := 'ERROR: no net ' + NetName + ' on the board';
        Exit;
    end;
    TrackList := TStringList.Create;
    ViaList := TStringList.Create;
    LayerList := TStringList.Create;
    Items := TStringList.Create;
    Made := TStringList.Create;
    Props := TStringList.Create;
    Created := TInterfaceList.Create;
    try
        TrackList.Text := StringReplace(Tracks, '~', #13#10, REPLACEALL);
        ViaList.Text := StringReplace(Vias, '~', #13#10, REPLACEALL);
        // Every layer is checked before PreProcess, as in CreateVias:
        // String2Layer alone accepts layers the board does not have
        Bad := '';
        // every layer the route names, also one that gets no copper
        LayerList.Text := StringReplace(Layers, '~', #13#10, REPLACEALL);
        for i := 0 to LayerList.Count - 1 do
            if Trim(LayerList[i]) <> '' then
            begin
                L := ResolveBoardLayer(Board, Trim(LayerList[i]));
                if (L = eNoLayer) or (L > eBottomLayer) then
                    Bad := Trim(LayerList[i]) + ' is not a signal layer of this board';
            end;
        for i := 0 to TrackList.Count - 1 do
            if Trim(TrackList[i]) <> '' then
            begin
                L := ResolveBoardLayer(Board, GetFieldFromPipeString(TrackList[i], 0));
                if (L = eNoLayer) or (L > eBottomLayer) then
                    Bad := GetFieldFromPipeString(TrackList[i], 0) + ' is not a signal layer of this board';
            end;
        for i := 0 to ViaList.Count - 1 do
            if Trim(ViaList[i]) <> '' then
            begin
                LowL := ResolveBoardLayer(Board, GetFieldFromPipeString(ViaList[i], 2));
                HighL := ResolveBoardLayer(Board, GetFieldFromPipeString(ViaList[i], 3));
                if (LowL = eNoLayer) or (HighL = eNoLayer) or (LowL > eBottomLayer) or (HighL > eBottomLayer) or
                   (LowL = HighL) then
                    Bad := 'a via joins two different signal layers of this board; ' +
                           GetFieldFromPipeString(ViaList[i], 2) + ' to ' + GetFieldFromPipeString(ViaList[i], 3) +
                           ' is not that';
            end;
        if Bad <> '' then
        begin
            Result := 'ERROR: ' + Bad + '; nothing was added';
            Exit;
        end;

        Pairs := 0;
        Hard := 0;
        Removed := False;
        BadVia := '';
        WasModified := QueryModifiedFlag(Board);
        // PostProcess must run whatever happens, or Altium's undo stays broken
        PCBServer.PreProcess;
        try
            for i := 0 to TrackList.Count - 1 do
            begin
                if Trim(TrackList[i]) = '' then Continue;
                Track := PCBServer.PCBObjectFactory(eTrackObject, eNoDimension, eCreate_Default);
                Track.x1 := Board.XOrigin + StrToInt(GetFieldFromPipeString(TrackList[i], 1));
                Track.y1 := Board.YOrigin + StrToInt(GetFieldFromPipeString(TrackList[i], 2));
                Track.x2 := Board.XOrigin + StrToInt(GetFieldFromPipeString(TrackList[i], 3));
                Track.y2 := Board.YOrigin + StrToInt(GetFieldFromPipeString(TrackList[i], 4));
                Track.Layer := ResolveBoardLayer(Board, GetFieldFromPipeString(TrackList[i], 0));
                Track.Net := Net;
                if Width > 0 then Track.Width := Width else Track.Width := MilsToCoord(10);
                Board.AddPCBObject(Track);
                PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Track.I_ObjectAddress);
                // The width rule for this net and layer, as interactive routing
                // uses it. A rule is found only for an object on the board, so
                // the width changes after AddPCBObject, inside Begin/EndModify.
                if Width <= 0 then
                begin
                    Rule := Board.FindDominantRuleForObject(Track, eRule_MaxMinWidth);
                    if Rule <> nil then
                    begin
                        GeoBeginModify(Track);
                        Track.Width := Rule.FavoredWidth(Track.Layer);
                        GeoEndModify(Track);
                    end;
                end;
                Created.Add(Track);
            end;
            for i := 0 to ViaList.Count - 1 do
            begin
                if Trim(ViaList[i]) = '' then Continue;
                LowL := ResolveBoardLayer(Board, GetFieldFromPipeString(ViaList[i], 2));
                HighL := ResolveBoardLayer(Board, GetFieldFromPipeString(ViaList[i], 3));
                Via := PCBServer.PCBObjectFactory(eViaObject, eNoDimension, eCreate_Default);
                Via.x := Board.XOrigin + StrToInt(GetFieldFromPipeString(ViaList[i], 0));
                Via.y := Board.YOrigin + StrToInt(GetFieldFromPipeString(ViaList[i], 1));
                // LowLayer and HighLayer are the lower and higher layer
                // numbers (Top Layer is 1), whichever end came first
                Via.LowLayer := Min(LowL, HighL);
                Via.HighLayer := Max(LowL, HighL);
                Via.Net := Net;
                if ViaSize > 0 then Via.Size := ViaSize else Via.Size := MilsToCoord(20);
                if ViaHole > 0 then Via.HoleSize := ViaHole else Via.HoleSize := MilsToCoord(10);
                Board.AddPCBObject(Via);
                PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration, Via.I_ObjectAddress);
                Rule := nil;
                if (ViaSize <= 0) or (ViaHole <= 0) then
                begin
                    Rule := Board.FindDominantRuleForObject(Via, eRule_RoutingViaStyle);
                    if Rule <> nil then
                    begin
                        GeoBeginModify(Via);
                        if ViaSize <= 0 then Via.Size := Rule.PreferedWidth;
                        if ViaHole <= 0 then Via.HoleSize := Rule.PreferedHoleWidth;
                        GeoEndModify(Via);
                    end;
                end;
                Created.Add(Via);
                // A hole not smaller than the diameter leaves no ring. A rule's
                // sizes are known only now, with the via on the board.
                if Via.HoleSize >= Via.Size then
                begin
                    if Rule <> nil then SizeFrom := 'routing via style rule ' + Rule.Name
                    else SizeFrom := 'default, no routing via style rule';
                    HoleFrom := SizeFrom;
                    // The values asked for, not the via's: Altium raises a
                    // via's size to its hole
                    AskedSize := MilsToCoord(20);
                    AskedHole := MilsToCoord(10);
                    if Rule <> nil then
                    begin
                        AskedSize := Rule.PreferedWidth;
                        AskedHole := Rule.PreferedHoleWidth;
                    end;
                    if ViaSize > 0 then AskedSize := ViaSize;
                    if ViaHole > 0 then AskedHole := ViaHole;
                    if ViaSize > 0 then SizeFrom := 'via_size argument';
                    if ViaHole > 0 then HoleFrom := 'via_hole argument';
                    BadVia := 'via_hole ' + QueryNumber(CoordToMils(AskedHole)) + ' mil (' + HoleFrom +
                              ') is not smaller than its diameter ' + QueryNumber(CoordToMils(AskedSize)) +
                              ' mil (' + SizeFrom + '): no fabricator can make such a via';
                end;
            end;
            if Check and (BadVia = '') then
                GeoCheckObjects(Board, Created, Items, GeoLargestGap(Board) + MilsToCoord(1), Pairs, Hard);
            for i := 0 to Created.Count - 1 do
                Made.Add('"' + JSONEscapeString(GeoRecord(Created.Items[i])) + '"');
            // Taken off inside the same undo step it was added in
            if (BadVia <> '') or (Undo and (Hard > 0)) then
            begin
                for i := 0 to Created.Count - 1 do
                begin
                    Prim := Created.Items[i];
                    Board.RemovePCBObject(Prim);
                    PCBServer.SendMessageToRobots(Board.I_ObjectAddress, c_Broadcast, PCBM_BoardRegisteration,
                                                  Prim.I_ObjectAddress);
                end;
                Removed := True;
            end;
        finally
            PCBServer.PostProcess;
        end;
        // Bring the ratsnest up to date on the net, as place_copper does, or
        // the lines the route now connects stay drawn. Net.Rebuild, not
        // Board.AnalyzeNet: analyzing splits the net's other tracks.
        // With the route taken off nothing changed: the board's modified flag
        // is put back as it was found.
        if Removed then
            QueryPutModifiedFlag(Board, WasModified)
        else
            Net.Rebuild;
        Board.ViewManager_FullUpdate;
        if BadVia <> '' then
            Result := 'ERROR: ' + BadVia + '; nothing was left on the board'
        else
        begin
            AddJSONProperty(Props, 'board_path', Board.FileName);
            AddJSONInteger(Props, 'origin_x', Board.XOrigin);
            AddJSONInteger(Props, 'origin_y', Board.YOrigin);
            AddJSONBoolean(Props, 'removed_again', Removed);
            AddJSONInteger(Props, 'pairs_checked', Pairs);
            Props.Add(BuildJSONArray(Made, 'created'));
            Props.Add(BuildJSONArray(Items, 'violations'));
            Result := BuildJSONObject(Props);
        end;
    finally
        TrackList.Free;
        ViaList.Free;
        LayerList.Free;
        Items.Free;
        Made.Free;
        Props.Free;
        Created.Free;
    end;
end;

// geometry requests: "geometry" names the command (area, outline, clearance,
// check, drag)
function ExecuteGeometry(RequestData: TStringList): String;
var
    Board : IPCB_Board;
    Cmd   : String;
begin
    Board := GetBoardSafe(0);
    if Board = nil then
    begin
        Result := 'ERROR: no PCB is focused';
        Exit;
    end;
    Cmd := RequestText(RequestData, 'geometry', '');
    if Cmd = 'area' then
        // The box is relative to the board origin, as in the other PCB tools
        Result := ObjectsInArea(Board, Board.XOrigin + StrToInt(RequestText(RequestData, 'x1', '0')),
                                Board.YOrigin + StrToInt(RequestText(RequestData, 'y1', '0')),
                                Board.XOrigin + StrToInt(RequestText(RequestData, 'x2', '0')),
                                Board.YOrigin + StrToInt(RequestText(RequestData, 'y2', '0')),
                                RequestText(RequestData, 'kinds', ''),
                                StrToInt(RequestText(RequestData, 'limit', '500')),
                                RequestText(RequestData, 'shapes', 'false') = 'true',
                                RequestText(RequestData, 'include_hidden', 'false') = 'true')
    else if Cmd = 'outline' then
        Result := GeoOutline(Board)
    else if Cmd = 'clearance' then
        Result := GeoClearance(Board, RequestText(RequestData, 'a', ''), RequestText(RequestData, 'b', ''))
    else if Cmd = 'locate' then
        Result := GeoLocate(Board, RequestText(RequestData, 'refs', ''))
    else if Cmd = 'route' then
        Result := GeoRoute(Board, RequestText(RequestData, 'net', ''), RequestText(RequestData, 'tracks', ''),
                           RequestText(RequestData, 'vias', ''), RequestText(RequestData, 'layers', ''),
                           StrToInt(RequestText(RequestData, 'width', '0')),
                           StrToInt(RequestText(RequestData, 'via_size', '0')),
                           StrToInt(RequestText(RequestData, 'via_hole', '0')),
                           RequestText(RequestData, 'check', 'true') = 'true',
                           RequestText(RequestData, 'undo_on_violation', 'false') = 'true')
    else if Cmd = 'check' then
        Result := GeoCheck(Board, RequestText(RequestData, 'refs', ''), RequestText(RequestData, 'x1', '') <> '',
                           Board.XOrigin + StrToIntDef(RequestText(RequestData, 'x1', '0'), 0),
                           Board.YOrigin + StrToIntDef(RequestText(RequestData, 'y1', '0'), 0),
                           Board.XOrigin + StrToIntDef(RequestText(RequestData, 'x2', '0'), 0),
                           Board.YOrigin + StrToIntDef(RequestText(RequestData, 'y2', '0'), 0),
                           StrToInt(RequestText(RequestData, 'limit', '300')),
                           StrToIntDef(RequestText(RequestData, 'margin', '-1'), -1))
    else if Cmd = 'drag' then
        Result := DragCopper(Board, RequestText(RequestData, 'ref', ''),
                             StrToInt(RequestText(RequestData, 'dx', '0')),
                             StrToInt(RequestText(RequestData, 'dy', '0')),
                             RequestText(RequestData, 'dry_run', 'false') = 'true')
    else
        Result := 'ERROR: unknown geometry command ' + Cmd;
end;
