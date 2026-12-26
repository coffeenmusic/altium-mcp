var
    // What edit_schematic operations report beyond success: one JSON object
    // per operation that has more to say (replace_component). Set only
    // while EditSchematic runs
    SchEditDetails : TStringList;
    // The parts replace_component loads before an edit starts (see
    // PreloadReplacements), and which REPLACE record is next
    SchReplaceLoaded : TInterfaceList;
    SchReplaceSlots : TStringList;
    // Why a REPLACE record's part could not be loaded, one entry per record
    SchReplaceWhy : TStringList;
    SchReplaceNext : Integer;

// Helper function to convert string to pin electrical type
function StrToPinElectricalType(ElecType: String): TPinElectrical;
begin
    if ElecType = 'eElectricHiZ' then
        Result := eElectricHiZ
    else if ElecType = 'eElectricInput' then
        Result := eElectricInput
    else if ElecType = 'eElectricIO' then
        Result := eElectricIO
    else if ElecType = 'eElectricOpenCollector' then
        Result := eElectricOpenCollector
    else if ElecType = 'eElectricOpenEmitter' then
        Result := eElectricOpenEmitter
    else if ElecType = 'eElectricOutput' then
        Result := eElectricOutput
    else if ElecType = 'eElectricPassive' then
        Result := eElectricPassive
    else if ElecType = 'eElectricPower' then
        Result := eElectricPower
    else
        Result := eElectricPassive; // Default
end;

// Helper function to convert string to pin orientation
function StrToPinOrientation(Orient: String): TRotationBy90;
begin
    if Orient = 'eRotate0' then
        Result := eRotate0
    else if Orient = 'eRotate90' then
        Result := eRotate90
    else if Orient = 'eRotate180' then
        Result := eRotate180
    else if Orient = 'eRotate270' then
        Result := eRotate270
    else
        Result := eRotate0; // Default
end;

// Function to get current schematic library component data
function GetLibrarySymbolReference(ROOT_DIR: String): String;
var
    CurrentLib       : ISch_Lib;
    SchComponent     : ISch_Component;
    PinIterator      : ISch_Iterator;
    Pin              : ISch_Pin;
    ComponentProps   : TStringList;
    PinsArray        : TStringList;
    PinProps         : TStringList;
    OutputLines      : TStringList;
    PinName, PinNum  : String;
    PinType          : String;
    PinOrient        : String;
    PinX, PinY       : Integer;
begin
    Result := '';
    
    // Check if we have a schematic library document
    CurrentLib := SchServer.GetCurrentSchDocument;
    if (CurrentLib <> nil) then
        if (CurrentLib.ObjectID <> eSchLib) then CurrentLib := nil;
    if (CurrentLib = nil) then
    begin
        Result := 'ERROR: Please open a schematic library document';
        Exit;
    end;
    
    // Get the currently focused component from the library
    SchComponent := CurrentLib.CurrentSchComponent;
    if SchComponent = Nil Then
    begin
        Result := 'ERROR: No component is currently selected in the library';
        Exit;
    end;
    
    // Create component properties
    ComponentProps := TStringList.Create;
    
    try
        // Add basic component properties
        AddJSONProperty(ComponentProps, 'library_name', ExtractFileName(CurrentLib.DocumentName));
        AddJSONProperty(ComponentProps, 'component_name', SchComponent.LibReference);
        AddJSONProperty(ComponentProps, 'description', SchComponent.ComponentDescription);
        AddJSONProperty(ComponentProps, 'designator', SchComponent.Designator.Text);
        AddJSONInteger(ComponentProps, 'part_count', SchComponent.PartCount);

        // Create an array for pins
        PinsArray := TStringList.Create;
        
        try
            // Create pin iterator
            PinIterator := SchComponent.SchIterator_Create;
            PinIterator.AddFilter_ObjectSet(MkSet(ePin));
            
            Pin := PinIterator.FirstSchObject;
            
            // Process all pins
            while (Pin <> nil) do
            begin
                // Create pin properties
                PinProps := TStringList.Create;
                
                try
                    // Get pin properties
                    PinNum := Pin.Designator;
                    PinName := Pin.Name;
                    
                    // Convert electrical type to string
                    case Pin.Electrical of
                        eElectricHiZ: PinType := 'eElectricHiZ';
                        eElectricInput: PinType := 'eElectricInput';
                        eElectricIO: PinType := 'eElectricIO';
                        eElectricOpenCollector: PinType := 'eElectricOpenCollector';
                        eElectricOpenEmitter: PinType := 'eElectricOpenEmitter';
                        eElectricOutput: PinType := 'eElectricOutput';
                        eElectricPassive: PinType := 'eElectricPassive';
                        eElectricPower: PinType := 'eElectricPower';
                        else PinType := 'eElectricPassive';
                    end;
                    
                    // Convert orientation to string
                    case Pin.Orientation of
                        eRotate0: PinOrient := 'eRotate0';
                        eRotate90: PinOrient := 'eRotate90';
                        eRotate180: PinOrient := 'eRotate180';
                        eRotate270: PinOrient := 'eRotate270';
                        else PinOrient := 'eRotate0';
                    end;
                    
                    // Get coordinates
                    PinX := CoordToMils(Pin.Location.X);
                    PinY := CoordToMils(Pin.Location.Y);
                    
                    // Add pin properties
                    AddJSONProperty(PinProps, 'pin_number', PinNum);
                    AddJSONProperty(PinProps, 'pin_name', PinName);
                    AddJSONProperty(PinProps, 'pin_type', PinType);
                    AddJSONProperty(PinProps, 'pin_orientation', PinOrient);
                    AddJSONNumber(PinProps, 'x', PinX);
                    AddJSONNumber(PinProps, 'y', PinY);
                    AddJSONInteger(PinProps, 'owner_part_id', Pin.OwnerPartId);

                    // Add this pin to the pins array
                    PinsArray.Add(BuildJSONObject(PinProps, 1));
                    
                    // Move to next pin
                    Pin := PinIterator.NextSchObject;
                finally
                    PinProps.Free;
                end;
            end;
            
            SchComponent.SchIterator_Destroy(PinIterator);
            
            // Add pins array to component - pass empty string as the array name
            // because we're adding it directly to the ComponentProps
            ComponentProps.Add('"pins": ' + BuildJSONArray(PinsArray));
            
            // Build final JSON
            OutputLines := TStringList.Create;
            
            try
                OutputLines.Text := BuildJSONObject(ComponentProps);
                Result := WriteJSONToFile(OutputLines, ROOT_DIR+'temp_symbol_reference.json');
            finally
                OutputLines.Free;
            end;
        finally
            PinsArray.Free;
        end;
    finally
        ComponentProps.Free;
    end;
end;

function CreateSchematicSymbol(SymbolName: String; PinsList: TStringList; GraphicsList: TStringList; PartCount: Integer = 1): String;
var
    CurrentLib       : ISch_Lib;
    SchComponent     : ISch_Component;
    SchPin           : ISch_Pin;
    R                : ISch_Rectangle;
    SchLine          : ISch_Line;
    SchPolyline      : ISch_Polyline;
    SchPolygon       : ISch_Polygon;
    SchArc           : ISch_Arc;
    SchEllipse       : ISch_Ellipse;
    SchLabel         : ISch_Label;
    I, J, PinCount   : Integer;
    GraphicsCount    : Integer;
    Entry            : String;
    FieldValue       : String;
    GType            : String;
    GPart            : Integer;
    GWidth           : Integer;
    FIdx, VCount, V  : Integer;
    PinName, PinNum  : String;
    PinType          : String;
    PinOrient        : String;
    PinX, PinY       : Integer;
    PinOwnerPartId   : Integer;
    PinElec          : TPinElectrical;
    PinOrientation   : TRotationBy90;
    MinX, MaxX, MinY, MaxY : Integer;
    HasPins          : Boolean;
    ResultProps      : TStringList;
    Description      : String;
    OutputLines      : TStringList;
begin
    // Check if we have a schematic library document
    CurrentLib := SchServer.GetCurrentSchDocument;
    if (CurrentLib <> nil) then
        if (CurrentLib.ObjectID <> eSchLib) then CurrentLib := nil;
    if (CurrentLib = nil) then
    begin
        Result := 'ERROR: Please open a schematic library document';
        Exit;
    end;

    Description := 'New Component';  // Default description

    // Parse the pins list for description and auto-detect PartCount from max owner_part_id
    for I := 0 to PinsList.Count - 1 do
    begin
        if (Pos('Description=', PinsList[I]) = 1) then
        begin
            Description := Copy(PinsList[I], 13, Length(PinsList[I]) - 12);
        end
        else
        begin
            FieldValue := Trim(GetFieldFromPipeString(PinsList[I], 6));
            if (FieldValue <> '') then
            begin
                PinOwnerPartId := StrToInt(FieldValue);
                if (PinOwnerPartId > PartCount) then
                    PartCount := PinOwnerPartId;
            end;
        end;
    end;

    // Also auto-detect PartCount from graphics owner part ids
    if (GraphicsList <> nil) then
        for I := 0 to GraphicsList.Count - 1 do
        begin
            FieldValue := Trim(GetFieldFromPipeString(GraphicsList[I], 1));
            if (FieldValue <> '') then
            begin
                GPart := StrToInt(FieldValue);
                if (GPart > PartCount) then
                    PartCount := GPart;
            end;
        end;

    // One undo step; this is also what marks the library as modified (the
    // user saves it)
    SchServer.ProcessControl.PreProcess(CurrentLib, '');

    // Create a library component (a page of the library is created)
    SchComponent := SchServer.SchObjectFactory(eSchComponent, eCreate_Default);
    if (SchComponent = Nil) Then
    begin
        SchServer.ProcessControl.PostProcess(CurrentLib, '');
        Result := 'ERROR: Failed to create component';
        Exit;
    end;

    // Set up parameters for the library component
    SchComponent.CurrentPartID := 1;
    SchComponent.DisplayMode := 0;
    SchComponent.PartCount := PartCount;

    // Define the LibReference and component description
    SchComponent.LibReference := SymbolName;
    SchComponent.ComponentDescription := Description;
    SchComponent.Designator.Text := 'U?';

    // Create a body for each part: an auto-sized rectangle when no explicit
    // graphics are given (legacy behavior), otherwise the caller's graphics
    // define the body and only the designator position is derived from pins
    PinCount := 0;
    if (GraphicsList <> nil) then
        GraphicsCount := GraphicsList.Count
    else
        GraphicsCount := 0;

    for J := 1 to PartCount do
    begin
        // Compute bounding box for this part's pins (including shared pins with OwnerPartId=0)
        MinX := 9999; MaxX := -9999; MinY := 9999; MaxY := -9999;
        HasPins := False;

        for I := 0 to PinsList.Count - 1 do
        begin
            if (Pos('Description=', PinsList[I]) = 1) then Continue;

            FieldValue := Trim(GetFieldFromPipeString(PinsList[I], 4));
            if (FieldValue = '') then Continue;
            PinX := StrToInt(FieldValue);
            PinY := StrToInt(Trim(GetFieldFromPipeString(PinsList[I], 5)));

            // Determine owner part id (default 1 for backward compatibility)
            FieldValue := Trim(GetFieldFromPipeString(PinsList[I], 6));
            if (FieldValue <> '') then
                PinOwnerPartId := StrToInt(FieldValue)
            else
                PinOwnerPartId := 1;

            // Include pin in this part's bounding box if it belongs to this part or is shared (0)
            if (PinOwnerPartId = J) or (PinOwnerPartId = 0) then
            begin
                MinX := Min(MinX, PinX);
                MaxX := Max(MaxX, PinX);
                MinY := Min(MinY, PinY);
                MaxY := Max(MaxY, PinY);
                HasPins := True;
            end;
        end;

        // Default rectangle if no pins for this part
        if not HasPins then
        begin
            MinX := 300; MinY := 0; MaxX := 1000; MaxY := 1000;
        end;

        // Create an auto-sized body rectangle only when no graphics are
        // given AND the part actually has content - a symbol with neither
        // pins nor graphics stays empty
        if (GraphicsCount = 0) and HasPins then
        begin
            R := SchServer.SchObjectFactory(eRectangle, eCreate_Default);
            if (R <> Nil) Then
            begin
                R.LineWidth := eSmall;
                R.Location := Point(MilsToCoord(MinX), MilsToCoord(MinY - 100));
                R.Corner := Point(MilsToCoord(MaxX), MilsToCoord(MaxY + 100));
                R.AreaColor := $00B0FFFF; // Yellow (BGR format)
                R.Color := $00FF0000;     // Blue (BGR format)
                R.IsSolid := True;
                R.OwnerPartId := J;
                R.OwnerPartDisplayMode := 0;
                SchComponent.AddSchObject(R);
            end;
        end;

        // Position designator using Part 1's bounding box
        if (J = 1) then
            SchComponent.Designator.Location := Point(MilsToCoord(MinX), MilsToCoord(MaxY + 100));
    end;

    // Create explicit graphic primitives. Entry formats (coords in mils,
    // width 0..3 = zero/small/medium/large, solid 0/1):
    //   line|part|width|x1|y1|x2|y2
    //   polyline|part|width|x1|y1|x2|y2|...
    //   polygon|part|width|solid|x1|y1|x2|y2|...
    //   rectangle|part|width|solid|x1|y1|x2|y2
    //   arc|part|width|cx|cy|radius|start_angle|end_angle
    //   ellipse|part|width|solid|cx|cy|radius|secondary_radius
    //   label|part|x|y|text
    for I := 0 to GraphicsCount - 1 do
    begin
        Entry := Trim(GraphicsList[I]);
        if (Entry = '') then Continue;

        GType := LowerCase(Trim(GetFieldFromPipeString(Entry, 0)));

        FieldValue := Trim(GetFieldFromPipeString(Entry, 1));
        if (FieldValue <> '') then
            GPart := StrToInt(FieldValue)
        else
            GPart := 1;

        FieldValue := Trim(GetFieldFromPipeString(Entry, 2));
        if (FieldValue <> '') then
            GWidth := StrToInt(FieldValue)
        else
            GWidth := 1;

        if (GType = 'line') then
        begin
            SchLine := SchServer.SchObjectFactory(eLine, eCreate_Default);
            if (SchLine <> Nil) then
            begin
                SchLine.LineWidth := GWidth;
                SchLine.Location := Point(MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 3))),
                                          MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 4))));
                SchLine.Corner := Point(MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 5))),
                                        MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 6))));
                SchLine.OwnerPartId := GPart;
                SchLine.OwnerPartDisplayMode := 0;
                SchComponent.AddSchObject(SchLine);
            end;
        end
        else if (GType = 'polyline') then
        begin
            SchPolyline := SchServer.SchObjectFactory(ePolyline, eCreate_Default);
            if (SchPolyline <> Nil) then
            begin
                SchPolyline.LineWidth := GWidth;
                // Count coordinate fields from index 3 up
                VCount := 0;
                while (Trim(GetFieldFromPipeString(Entry, 3 + VCount)) <> '') do
                    VCount := VCount + 1;
                VCount := VCount div 2;
                SchPolyline.VerticesCount := VCount;
                for V := 1 to VCount do
                    SchPolyline.Vertex[V] := Point(MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 3 + (V-1)*2))),
                                                   MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 4 + (V-1)*2))));
                SchPolyline.OwnerPartId := GPart;
                SchPolyline.OwnerPartDisplayMode := 0;
                SchComponent.AddSchObject(SchPolyline);
            end;
        end
        else if (GType = 'polygon') then
        begin
            SchPolygon := SchServer.SchObjectFactory(ePolygon, eCreate_Default);
            if (SchPolygon <> Nil) then
            begin
                SchPolygon.LineWidth := GWidth;
                SchPolygon.IsSolid := (Trim(GetFieldFromPipeString(Entry, 3)) = '1');
                SchPolygon.AreaColor := $00B0FFFF; // Standard body yellow (BGR)
                SchPolygon.Color := $00FF0000;     // Standard body blue (BGR)
                VCount := 0;
                while (Trim(GetFieldFromPipeString(Entry, 4 + VCount)) <> '') do
                    VCount := VCount + 1;
                VCount := VCount div 2;
                SchPolygon.VerticesCount := VCount;
                for V := 1 to VCount do
                    SchPolygon.Vertex[V] := Point(MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 4 + (V-1)*2))),
                                                  MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 5 + (V-1)*2))));
                SchPolygon.OwnerPartId := GPart;
                SchPolygon.OwnerPartDisplayMode := 0;
                SchComponent.AddSchObject(SchPolygon);
            end;
        end
        else if (GType = 'rectangle') then
        begin
            R := SchServer.SchObjectFactory(eRectangle, eCreate_Default);
            if (R <> Nil) then
            begin
                R.LineWidth := GWidth;
                R.IsSolid := (Trim(GetFieldFromPipeString(Entry, 3)) = '1');
                R.AreaColor := $00B0FFFF;
                R.Color := $00FF0000;
                R.Location := Point(MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 4))),
                                    MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 5))));
                R.Corner := Point(MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 6))),
                                  MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 7))));
                R.OwnerPartId := GPart;
                R.OwnerPartDisplayMode := 0;
                SchComponent.AddSchObject(R);
            end;
        end
        else if (GType = 'arc') then
        begin
            SchArc := SchServer.SchObjectFactory(eArc, eCreate_Default);
            if (SchArc <> Nil) then
            begin
                SchArc.LineWidth := GWidth;
                SchArc.Location := Point(MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 3))),
                                         MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 4))));
                SchArc.Radius := MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 5)));
                SchArc.StartAngle := SafeStrToFloat(GetFieldFromPipeString(Entry, 6));
                SchArc.EndAngle := SafeStrToFloat(GetFieldFromPipeString(Entry, 7));
                SchArc.OwnerPartId := GPart;
                SchArc.OwnerPartDisplayMode := 0;
                SchComponent.AddSchObject(SchArc);
            end;
        end
        else if (GType = 'elliptical_arc') then
        begin
            SchArc := SchServer.SchObjectFactory(eEllipticalArc, eCreate_Default);
            if (SchArc <> Nil) then
            begin
                SchArc.LineWidth := GWidth;
                SchArc.Location := Point(MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 3))),
                                         MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 4))));
                SchArc.Radius := MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 5)));
                SchArc.SecondaryRadius := MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 6)));
                SchArc.StartAngle := SafeStrToFloat(GetFieldFromPipeString(Entry, 7));
                SchArc.EndAngle := SafeStrToFloat(GetFieldFromPipeString(Entry, 8));
                SchArc.OwnerPartId := GPart;
                SchArc.OwnerPartDisplayMode := 0;
                SchComponent.AddSchObject(SchArc);
            end;
        end
        else if (GType = 'ellipse') then
        begin
            SchEllipse := SchServer.SchObjectFactory(eEllipse, eCreate_Default);
            if (SchEllipse <> Nil) then
            begin
                SchEllipse.LineWidth := GWidth;
                SchEllipse.IsSolid := (Trim(GetFieldFromPipeString(Entry, 3)) = '1');
                SchEllipse.Location := Point(MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 4))),
                                             MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 5))));
                SchEllipse.Radius := MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 6)));
                SchEllipse.SecondaryRadius := MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 7)));
                SchEllipse.OwnerPartId := GPart;
                SchEllipse.OwnerPartDisplayMode := 0;
                SchComponent.AddSchObject(SchEllipse);
            end;
        end
        else if (GType = 'label') then
        begin
            SchLabel := SchServer.SchObjectFactory(eLabel, eCreate_Default);
            if (SchLabel <> Nil) then
            begin
                // label|part|x|y|text (no width field)
                SchLabel.Location := Point(MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 2))),
                                           MilsToCoord(SafeStrToFloat(GetFieldFromPipeString(Entry, 3))));
                SchLabel.Text := GetFieldFromPipeString(Entry, 4);
                SchLabel.OwnerPartId := GPart;
                SchLabel.OwnerPartDisplayMode := 0;
                SchComponent.AddSchObject(SchLabel);
            end;
        end;
    end;

    // Add pins to the component. Format:
    //   number|name|electrical|orientation|x|y[|owner_part_id[|length[|show_name[|show_designator]]]]
    for I := 0 to PinsList.Count - 1 do
    begin
        if (Pos('Description=', PinsList[I]) = 1) then Continue;

        Entry := PinsList[I];
        FieldValue := Trim(GetFieldFromPipeString(Entry, 5));
        if (FieldValue = '') then Continue;

        PinNum := Trim(GetFieldFromPipeString(Entry, 0));
        // Pin name is NOT trimmed: some libraries carry trailing spaces in
        // pin names and round-trip fidelity preserves them exactly
        PinName := GetFieldFromPipeString(Entry, 1);
        PinType := Trim(GetFieldFromPipeString(Entry, 2));
        PinOrient := Trim(GetFieldFromPipeString(Entry, 3));
        PinX := StrToInt(Trim(GetFieldFromPipeString(Entry, 4)));
        PinY := StrToInt(FieldValue);

        // Determine owner part id (default 1 for backward compatibility)
        FieldValue := Trim(GetFieldFromPipeString(Entry, 6));
        if (FieldValue <> '') then
            PinOwnerPartId := StrToInt(FieldValue)
        else
            PinOwnerPartId := 1;

        // Create a pin
        SchPin := SchServer.SchObjectFactory(ePin, eCreate_Default);
        if (SchPin = Nil) Then
            Continue;

        // Set pin properties
        PinElec := StrToPinElectricalType(PinType);
        PinOrientation := StrToPinOrientation(PinOrient);

        SchPin.Designator := PinNum;
        SchPin.Name := PinName;
        SchPin.Electrical := PinElec;
        SchPin.Orientation := PinOrientation;
        SchPin.Location := Point(MilsToCoord(PinX), MilsToCoord(PinY));

        // Optional pin length in mils
        FieldValue := Trim(GetFieldFromPipeString(Entry, 7));
        if (FieldValue <> '') then
            SchPin.PinLength := MilsToCoord(SafeStrToFloat(FieldValue));

        // Optional name/designator visibility (1 = shown, 0 = hidden)
        FieldValue := Trim(GetFieldFromPipeString(Entry, 8));
        if (FieldValue <> '') then
            SchPin.ShowName := (FieldValue = '1');
        FieldValue := Trim(GetFieldFromPipeString(Entry, 9));
        if (FieldValue <> '') then
            SchPin.ShowDesignator := (FieldValue = '1');

        // Set ownership to the specified part (0 = shared across all parts)
        SchPin.OwnerPartId := PinOwnerPartId;
        SchPin.OwnerPartDisplayMode := 0;

        SchComponent.AddSchObject(SchPin);
        PinCount := PinCount + 1;
    end;

    // Add the component to the library and register it with the document
    CurrentLib.AddSchComponent(SchComponent);
    SchServer.RobotManager.SendMessage(CurrentLib.I_ObjectAddress, c_BroadCast, SCHM_PrimitiveRegistration, SchComponent.I_ObjectAddress);
    SchServer.ProcessControl.PostProcess(CurrentLib, '');
    CurrentLib.CurrentSchComponent := SchComponent;
    // Adding a symbol from a script does not set the library's modified
    // flag, so closing it would drop the symbol without asking (#30)
    MarkDocumentModified(CurrentLib.DocumentName);

    // Refresh library
    CurrentLib.GraphicallyInvalidate;

    // Create result JSON
    ResultProps := TStringList.Create;
    try
        AddJSONBoolean(ResultProps, 'success', True);
        AddJSONProperty(ResultProps, 'component_name', SymbolName);
        AddJSONInteger(ResultProps, 'pins_count', PinCount);
        AddJSONInteger(ResultProps, 'part_count', PartCount);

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
    end;
end;

// Function to search for a symbol in a schematic library and navigate to it
function SearchLibrarySymbol(ROOT_DIR: String; LibraryPath: String; SymbolName: String): String;
var
    CurrentLib       : ISch_Lib;
    LibIterator      : ISch_Iterator;
    LibComp          : ISch_Component;
    MatchedComp      : ISch_Component;
    ResultProps      : TStringList;
    MatchesArray     : TStringList;
    AllSymbolsArray  : TStringList;
    MatchProps       : TStringList;
    OutputLines      : TStringList;
    SearchUpper      : String;
    LibRefUpper      : String;
    MatchCount       : Integer;
    ServerDoc        : IServerDocument;
    OpenDlg          : TOpenDialog;
    NeedToOpen       : Boolean;
begin
    Result := '';
    MatchedComp := Nil;
    MatchCount := 0;
    SearchUpper := UpperCase(SymbolName);
    NeedToOpen := False;

    // If a library path is provided, open it
    if (LibraryPath <> '') then
    begin
        NeedToOpen := True;
    end
    else
    begin
        // No path provided - check if a SchLib is already open
        if (SchServer <> Nil) then
        begin
            CurrentLib := SchServer.GetCurrentSchDocument;
            if (CurrentLib <> Nil) and (CurrentLib.ObjectID = eSchLib) then
                NeedToOpen := False  // Already have a SchLib open
            else
                NeedToOpen := True;  // No SchLib open, need to browse
        end
        else
            NeedToOpen := True;
    end;

    // If we need to open a library and no path was given, prompt the user
    if NeedToOpen and (LibraryPath = '') then
    begin
        OpenDlg := TOpenDialog.Create(nil);
        try
            OpenDlg.Title := 'Select Schematic Library (.SchLib)';
            OpenDlg.Filter := 'Schematic Library (*.SchLib)|*.SchLib|All Files (*.*)|*.*';
            OpenDlg.FilterIndex := 1;
            if OpenDlg.Execute then
                LibraryPath := OpenDlg.FileName
            else
            begin
                Result := 'ERROR: No library selected. User cancelled the file browser.';
                Exit;
            end;
        finally
            OpenDlg.Free;
        end;
    end;

    // Open the library if we have a path
    if (LibraryPath <> '') then
    begin
        // Check if the file exists
        if not FileExists(LibraryPath) then
        begin
            Result := 'ERROR: Library file not found: ' + LibraryPath;
            Exit;
        end;

        // Open the library, or only focus it when it is already open
        ServerDoc := OpenLibraryDocument('SchLib', LibraryPath);
        if ServerDoc = Nil then
        begin
            Result := 'ERROR: Failed to open library: ' + LibraryPath;
            Exit;
        end;
    end;

    // Get the current schematic library document
    CurrentLib := SchServer.GetCurrentSchDocument;
    if CurrentLib = Nil then
    begin
        Result := 'ERROR: No schematic library document is currently open';
        Exit;
    end;

    if (CurrentLib.ObjectID <> eSchLib) then
    begin
        Result := 'ERROR: Current document is not a schematic library. Please open a .SchLib file';
        Exit;
    end;

    // Create arrays for results
    MatchesArray := TStringList.Create;
    AllSymbolsArray := TStringList.Create;
    ResultProps := TStringList.Create;

    try
        // Create library iterator to enumerate all symbols
        // NOTE: Must use SchLibIterator_Create (not SchIterator_Create) for SchLib documents
        LibIterator := CurrentLib.SchLibIterator_Create;
        LibIterator.AddFilter_ObjectSet(MkSet(eSchComponent));

        LibComp := LibIterator.FirstSchObject;
        while (LibComp <> Nil) do
        begin
            LibRefUpper := UpperCase(LibComp.LibReference);

            // Add to all symbols list
            AllSymbolsArray.Add('"' + LibComp.LibReference + '"');

            // Check for partial match
            if (Pos(SearchUpper, LibRefUpper) > 0) then
            begin
                MatchCount := MatchCount + 1;

                // Record this match
                MatchProps := TStringList.Create;
                try
                    AddJSONProperty(MatchProps, 'name', LibComp.LibReference);
                    AddJSONProperty(MatchProps, 'description', LibComp.ComponentDescription);

                    // Check for exact match
                    if (LibRefUpper = SearchUpper) then
                        AddJSONBoolean(MatchProps, 'exact_match', True)
                    else
                        AddJSONBoolean(MatchProps, 'exact_match', False);

                    MatchesArray.Add(BuildJSONObject(MatchProps, 1));
                finally
                    MatchProps.Free;
                end;

                // Prefer exact match, otherwise use first partial match
                if (LibRefUpper = SearchUpper) then
                    MatchedComp := LibComp
                else if (MatchedComp = Nil) then
                    MatchedComp := LibComp;
            end;

            LibComp := LibIterator.NextSchObject;
        end;

        CurrentLib.SchIterator_Destroy(LibIterator);

        // Navigate to the matched component if found
        if (MatchedComp <> Nil) then
        begin
            CurrentLib.CurrentSchComponent := MatchedComp;
            CurrentLib.GraphicallyInvalidate;

            AddJSONBoolean(ResultProps, 'found', True);
            AddJSONProperty(ResultProps, 'navigated_to', MatchedComp.LibReference);
            AddJSONProperty(ResultProps, 'description', MatchedComp.ComponentDescription);
        end
        else
        begin
            AddJSONBoolean(ResultProps, 'found', False);
            AddJSONProperty(ResultProps, 'message', 'No symbol matching "' + SymbolName + '" was found');
        end;

        AddJSONInteger(ResultProps, 'match_count', MatchCount);
        AddJSONProperty(ResultProps, 'library_name', ExtractFileName(CurrentLib.DocumentName));
        AddJSONInteger(ResultProps, 'total_symbols', AllSymbolsArray.Count);
        ResultProps.Add('"matches": ' + BuildJSONArray(MatchesArray));

        // Build final JSON
        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONObject(ResultProps);
            Result := WriteJSONToFile(OutputLines, ROOT_DIR + 'temp_search_symbol.json');
        finally
            OutputLines.Free;
        end;
    finally
        MatchesArray.Free;
        AllSymbolsArray.Free;
        ResultProps.Free;
    end;
end;

// Create one symbol for CreateSymbolsBatch. Returns True when created.
function BatchCreateOne(SymName, SymDesc: String; PartCount: Integer; PinsList, GraphicsList: TStringList): Boolean;
var
    R: String;
begin
    Result := False;
    if (SymName = '') then Exit;
    if (SymDesc <> '') then
        PinsList.Add('Description=' + SymDesc);
    R := CreateSchematicSymbol(SymName, PinsList, GraphicsList, PartCount);
    Result := (Pos('"success": true', R) > 0);
end;

// Redraw the library editor's current symbol. The editor draws it from a
// picture built when the symbol became current, so objects added to it later
// (new parameters, a shown comment) are not drawn. GraphicallyInvalidate,
// Begin/EndModify on them, and making the same symbol current again all
// leave them undrawn; making another symbol current and then this one again
// rebuilds the picture. False when the library has no other symbol.
function RedrawCurrentSymbol(Lib: ISch_Lib): Boolean;
var
    Current : ISch_Component;
    Other   : ISch_Component;
    C       : ISch_Component;
    It      : ISch_Iterator;
begin
    Result := True;
    if (Lib = nil) then Exit;
    Current := Lib.CurrentSchComponent;
    if (Current = nil) then Exit;
    Other := nil;
    It := Lib.SchLibIterator_Create;
    It.AddFilter_ObjectSet(MkSet(eSchComponent));
    C := It.FirstSchObject;
    while (C <> nil) and (Other = nil) do
    begin
        if (C.I_ObjectAddress <> Current.I_ObjectAddress) then
            Other := C;
        C := It.NextSchObject;
    end;
    Lib.SchIterator_Destroy(It);
    if (Other = nil) then
    begin
        Result := False;
        Exit;
    end;
    Lib.CurrentSchComponent := Other;
    Lib.CurrentSchComponent := Current;
    Lib.GraphicallyInvalidate;
end;

// Finish the current symbol of a batch: create it (Mode 'SYMBOL') or find it
// (Mode 'EDITSYMBOL' - never created when missing), then apply its edit
// records. Returns 1 created, 2 edited, 0 nothing to do, -1 failed (the name
// is added to Failed, the reason to Problems).
function BatchFlushSymbol(Mode, SymName, SymDesc: String; PartCount: Integer;
    PinsList, GraphicsList, EditsList, Failed, Problems: TStringList): Integer;
var
    Lib  : ISch_Lib;
    Comp : ISch_Component;
begin
    Result := 0;
    if (SymName = '') then Exit;

    if (Mode = 'SYMBOL') then
    begin
        if not BatchCreateOne(SymName, SymDesc, PartCount, PinsList, GraphicsList) then
        begin
            Failed.Add('"' + JSONEscapeString(SymName) + '"');
            Result := -1;
            Exit;
        end;
        Result := 1;
    end
    else
        Result := 2;

    Comp := nil;
    Lib := SchServer.GetCurrentSchDocument;
    if (Lib <> nil) then
        if (Lib.ObjectID = eSchLib) then
            Comp := FindLibSymbol(Lib, SymName);
    if (Comp = nil) then
    begin
        if (Mode = 'EDITSYMBOL') then
        begin
            Failed.Add('"' + JSONEscapeString(SymName) + '"');
            Problems.Add('"' + JSONEscapeString(SymName + ': not in the focused schematic library (EDITSYMBOL never creates a symbol)') + '"');
            Result := -1;
        end
        else if (EditsList.Count > 0) then
            Problems.Add('"' + JSONEscapeString(SymName + ': created, but not found again to set its properties') + '"');
        Exit;
    end;
    ApplySymbolEdits(Lib, Comp, EditsList, Problems);
end;

// Create or edit many symbols in a single script run from a spec file. The
// file is plain text, one record per line, pipe-delimited (no JSON, so field
// text is preserved exactly):
//   LIBRARY|<path to .SchLib>            (optional first line - focus/open)
//   SYMBOL|<name>|<description>|<part_count>   start a new symbol
//   EDITSYMBOL|<name>                    start editing an existing symbol
//   PIN|<same fields as create_schematic_symbol pins>      (SYMBOL only)
//   GRAPHIC|<same entry format as create_schematic_symbol graphics>  (SYMBOL only)
//   COMMENT|<text>[|<visible 1/0>]       set the Comment (hidden unless visible is 1)
//   DESCRIPTION|<text>                   set the Description
//   SYMPARAM|<name>|<value>|<visible 1/0>[|x|y[|justification[|font name:size]]]
//   DESIGNATOR|<text>[|x|y[|justification[|font name:size[|autoposition 1/0]]]]
//   PINPARAM|<pin number>|<name>|<value>
//   PINDESC|<pin number>|<text>
//   PINSYMBOL|<pin number>|<inside|inside_edge|outside_edge|outside>|<IEEE symbol>
//   PINFUNC|<pin number>|<F1>/<F2>/...   (optional)
// Records belong to the most recent SYMBOL or EDITSYMBOL line. Far fewer
// Altium script launches than one create call per symbol.
function CreateSymbolsBatch(SpecFilePath: String): String;
var
    Lines         : TStringList;
    PinsList      : TStringList;
    GraphicsList  : TStringList;
    EditsList     : TStringList;
    FailedArray   : TStringList;
    ProblemsArray : TStringList;
    ResultProps   : TStringList;
    ServerDoc     : IServerDocument;
    Line, Kind    : String;
    LibPath       : String;
    Mode          : String;
    CurrentName   : String;
    CurrentDesc   : String;
    FieldValue    : String;
    PartCount     : Integer;
    CreatedCount  : Integer;
    EditedCount   : Integer;
    Outcome       : Integer;
    i             : Integer;
    EditsApplied  : Boolean;
    SymLib        : ISch_Lib;
begin
    EditsApplied := False;
    if not FileExists(SpecFilePath) then
    begin
        Result := 'ERROR: Spec file not found: ' + SpecFilePath;
        Exit;
    end;

    Lines := TStringList.Create;
    PinsList := TStringList.Create;
    GraphicsList := TStringList.Create;
    EditsList := TStringList.Create;
    FailedArray := TStringList.Create;
    ProblemsArray := TStringList.Create;
    ResultProps := TStringList.Create;
    Mode := '';
    CurrentName := '';
    CurrentDesc := '';
    PartCount := 1;
    CreatedCount := 0;
    EditedCount := 0;

    try
        Lines.LoadFromFile(SpecFilePath);

        // One extra pass: a final line that flushes the last symbol
        for i := 0 to Lines.Count do
        begin
            ReportProgress;
            if (i < Lines.Count) then
            begin
                Line := Lines[i];
                Kind := UpperCase(Trim(GetFieldFromPipeString(Line, 0)));
            end
            else
            begin
                Line := '';
                Kind := 'END';
            end;

            if (Kind = 'LIBRARY') then
            begin
                // Focus if already open; never re-open (reload discards
                // unsaved symbols). Stop unless that library is now the
                // focused one - never work on whatever else is focused.
                LibPath := Trim(GetFieldFromPipeString(Line, 1));
                if FileExists(LibPath) then
                    ServerDoc := OpenLibraryDocument('SchLib', LibPath);
                if not SchLibIsFocused(LibPath) then
                begin
                    Result := 'ERROR: Could not open and focus ' + LibPath + ' - nothing was created or edited';
                    Exit;
                end;
            end
            else if (Kind = 'SYMBOL') or (Kind = 'EDITSYMBOL') or (Kind = 'END') then
            begin
                // Before the first symbol: without a schematic library in
                // front every symbol would fail, with no reason given
                if (Kind <> 'END') and (Mode = '') then
                begin
                    SymLib := SchServer.GetCurrentSchDocument;
                    if (SymLib <> nil) then
                        if (SymLib.ObjectID <> eSchLib) then SymLib := nil;
                    if (SymLib = nil) then
                    begin
                        Result := 'ERROR: The focused document is not a schematic library (.SchLib) - focus one or start the spec with a LIBRARY| line. Nothing was created or edited';
                        Exit;
                    end;
                end;
                // Finish the previous symbol
                Outcome := BatchFlushSymbol(Mode, CurrentName, CurrentDesc, PartCount,
                                            PinsList, GraphicsList, EditsList, FailedArray, ProblemsArray);
                if (Outcome > 0) and (EditsList.Count > 0) then
                    EditsApplied := True;
                if (Outcome = 1) then
                    CreatedCount := CreatedCount + 1
                else if (Outcome = 2) then
                    EditedCount := EditedCount + 1;
                PinsList.Clear;
                GraphicsList.Clear;
                EditsList.Clear;
                Mode := Kind;
                CurrentName := Trim(GetFieldFromPipeString(Line, 1));
                CurrentDesc := '';
                PartCount := 1;
                if (Kind = 'SYMBOL') then
                begin
                    CurrentDesc := GetFieldFromPipeString(Line, 2);
                    FieldValue := Trim(GetFieldFromPipeString(Line, 3));
                    if (FieldValue <> '') then
                        PartCount := StrToInt(FieldValue);
                end;
            end
            else if (Kind = 'PIN') then
            begin
                if (Mode = 'SYMBOL') then
                    PinsList.Add(Copy(Line, 5, Length(Line)))
                else
                    ProblemsArray.Add('"' + JSONEscapeString('line ' + IntToStr(i + 1) + ': PIN only belongs to a SYMBOL') + '"');
            end
            else if (Kind = 'GRAPHIC') then
            begin
                if (Mode = 'SYMBOL') then
                    GraphicsList.Add(Copy(Line, 9, Length(Line)))
                else
                    ProblemsArray.Add('"' + JSONEscapeString('line ' + IntToStr(i + 1) + ': GRAPHIC only belongs to a SYMBOL') + '"');
            end
            else if (Kind = 'COMMENT') or (Kind = 'DESCRIPTION') or (Kind = 'SYMPARAM') or
                    (Kind = 'DESIGNATOR') or (Kind = 'PINPARAM') or (Kind = 'PINDESC') or (Kind = 'PINSYMBOL') or
                    (Kind = 'PINFUNC') then
            begin
                if (CurrentName <> '') then
                    EditsList.Add(Line)
                else
                    ProblemsArray.Add('"' + JSONEscapeString('line ' + IntToStr(i + 1) + ': ' + Kind + ' before any SYMBOL or EDITSYMBOL') + '"');
            end;
        end;

        // Created symbols mark the library already; edits alone do not
        if (EditedCount > 0) then
            MarkDocumentModified(LibPathOfFocusedSchLib(0));
        // Edits to the symbol on screen are not drawn until it is made current
        // again. Only the current symbol needs it: the others are drawn afresh
        // when selected.
        if EditsApplied then
        begin
            SymLib := SchServer.GetCurrentSchDocument;
            if (SymLib <> nil) then
                if (SymLib.ObjectID = eSchLib) then
                    if not RedrawCurrentSymbol(SymLib) then
                        ProblemsArray.Add('"' + JSONEscapeString(SymLib.CurrentSchComponent.LibReference +
                            ': the library has no other symbol to switch to, so the editor may not draw its ' +
                            'new parameters until the library is reopened') + '"');
        end;
        AddJSONInteger(ResultProps, 'created', CreatedCount);
        AddJSONInteger(ResultProps, 'edited', EditedCount);
        if (FailedArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(FailedArray, 'failed'))
        else
            ResultProps.Add('"failed": []');
        if (ProblemsArray.Count > 0) then
            ResultProps.Add(BuildJSONArray(ProblemsArray, 'problems'))
        else
            ResultProps.Add('"problems": []');

        Result := BuildJSONObject(ResultProps);
    finally
        Lines.Free;
        PinsList.Free;
        GraphicsList.Free;
        EditsList.Free;
        FailedArray.Free;
        ProblemsArray.Free;
        ResultProps.Free;
    end;
end;

// Dump the vertices of a polyline-like object as a JSON array property
procedure AddVerticesProperty(Props: TStringList; Poly: ISch_Polyline);
var
    VertsArray : TStringList;
    VProps     : TStringList;
    V          : Integer;
begin
    VertsArray := TStringList.Create;
    try
        for V := 1 to Poly.VerticesCount do
        begin
            VProps := TStringList.Create;
            try
                AddJSONNumber(VProps, 'x', CoordToMils(Poly.Vertex[V].X));
                AddJSONNumber(VProps, 'y', CoordToMils(Poly.Vertex[V].Y));
                VertsArray.Add(BuildJSONObject(VProps, 3));
            finally
                VProps.Free;
            end;
        end;
        Props.Add(BuildJSONArray(VertsArray, 'vertices', 2));
    finally
        VertsArray.Free;
    end;
end;

// Get the graphic primitives of symbols in a schematic library.
// SymbolName = '' -> inventory mode: every symbol with per-type primitive
// counts. SymbolName given -> full geometry dump of that symbol (mils).
function GetSymbolPrimitives(ROOT_DIR: String; LibraryPath: String; SymbolName: String): String;
var
    CurrentLib   : ISch_Lib;
    LibIterator  : ISch_Iterator;
    LibComp      : ISch_Component;
    PrimIterator : ISch_Iterator;
    Prim         : ISch_GraphicalObject;
    ServerDoc    : IServerDocument;
    ResultProps  : TStringList;
    SymbolsArray : TStringList;
    SymProps     : TStringList;
    PrimsArray   : TStringList;
    PrimProps    : TStringList;
    OutputLines  : TStringList;
    Counts       : TStringList;
    TypeName     : String;
    i            : Integer;
    Found        : Boolean;
    PinObj       : ISch_Pin;
begin
    Result := '';

    // Open the requested library, or use the currently focused SchLib.
    // IMPORTANT: if the document is already open, only focus it -
    // re-opening an open document reloads it from disk and silently
    // discards any unsaved changes (e.g. symbols created this session).
    if (LibraryPath <> '') then
    begin
        if not FileExists(LibraryPath) then
        begin
            Result := 'ERROR: Library file not found: ' + LibraryPath;
            Exit;
        end;
        ServerDoc := OpenLibraryDocument('SchLib', LibraryPath);
        if ServerDoc = Nil then
        begin
            Result := 'ERROR: Failed to open library: ' + LibraryPath;
            Exit;
        end;
    end;

    CurrentLib := SchServer.GetCurrentSchDocument;
    if (CurrentLib = Nil) or (CurrentLib.ObjectID <> eSchLib) then
    begin
        Result := 'ERROR: No schematic library is open (provide library_path or open a .SchLib)';
        Exit;
    end;

    ResultProps := TStringList.Create;
    SymbolsArray := TStringList.Create;
    Found := False;

    try
        AddJSONProperty(ResultProps, 'library_name', ExtractFileName(CurrentLib.DocumentName));

        LibIterator := CurrentLib.SchLibIterator_Create;
        LibIterator.AddFilter_ObjectSet(MkSet(eSchComponent));

        LibComp := LibIterator.FirstSchObject;
        while (LibComp <> Nil) do
        begin
            if (SymbolName = '') then
            begin
                // Inventory mode: count primitives by type
                Counts := TStringList.Create;
                SymProps := TStringList.Create;
                try
                    PrimIterator := LibComp.SchIterator_Create;
                    Prim := PrimIterator.FirstSchObject;
                    while (Prim <> Nil) do
                    begin
                        case Prim.ObjectId of
                            ePin:            TypeName := 'pins';
                            eRectangle:      TypeName := 'rectangles';
                            eLine:           TypeName := 'lines';
                            ePolyline:       TypeName := 'polylines';
                            ePolygon:        TypeName := 'polygons';
                            eArc:            TypeName := 'arcs';
                            eEllipticalArc:  TypeName := 'elliptical_arcs';
                            eEllipse:        TypeName := 'ellipses';
                            eBezier:         TypeName := 'beziers';
                            ePie:            TypeName := 'pies';
                            eRoundRectangle: TypeName := 'round_rectangles';
                            eLabel:          TypeName := 'labels';
                            eParameter:      TypeName := '';
                            eDesignator:     TypeName := '';
                        else
                            TypeName := 'other';
                        end;

                        if (TypeName <> '') then
                        begin
                            i := Counts.IndexOfName(TypeName);
                            if (i < 0) then
                                Counts.Add(TypeName + '=1')
                            else
                                Counts[i] := TypeName + '=' + IntToStr(StrToInt(Counts.ValueFromIndex[i]) + 1);
                        end;

                        Prim := PrimIterator.NextSchObject;
                    end;
                    LibComp.SchIterator_Destroy(PrimIterator);

                    AddJSONProperty(SymProps, 'name', LibComp.LibReference);
                    AddJSONProperty(SymProps, 'description', LibComp.ComponentDescription);
                    AddJSONInteger(SymProps, 'part_count', LibComp.PartCount);
                    for i := 0 to Counts.Count - 1 do
                        AddJSONInteger(SymProps, Counts.Names[i], StrToInt(Counts.ValueFromIndex[i]));

                    SymbolsArray.Add(BuildJSONObject(SymProps, 1));
                finally
                    Counts.Free;
                    SymProps.Free;
                end;
            end
            else if (SymbolName = '*') or (UpperCase(LibComp.LibReference) = UpperCase(SymbolName)) then
            begin
                // Dump mode: full geometry of every primitive.
                // SymbolName '*' dumps every symbol into the symbols array.
                Found := True;
                SymProps := TStringList.Create;
                PrimsArray := TStringList.Create;
                try
                    AddJSONProperty(SymProps, 'symbol_name', LibComp.LibReference);
                    AddJSONProperty(SymProps, 'description', LibComp.ComponentDescription);
                    AddJSONInteger(SymProps, 'part_count', LibComp.PartCount);
                    AddSymbolPropertiesJSON(SymProps, LibComp);

                    PrimIterator := LibComp.SchIterator_Create;
                    Prim := PrimIterator.FirstSchObject;
                    while (Prim <> Nil) do
                    begin
                        PrimProps := TStringList.Create;
                        try
                          // One unreadable primitive must not crash the dump:
                          // a property access that throws would otherwise leave
                          // the script paused in the debugger, wedging all
                          // later script runs
                          try
                            case Prim.ObjectId of
                                ePin:
                                begin
                                    PinObj := Prim;
                                    AddJSONProperty(PrimProps, 'type', 'pin');
                                    AddJSONProperty(PrimProps, 'pin_number', PinObj.Designator);
                                    AddJSONProperty(PrimProps, 'pin_name', PinObj.Name);
                                    AddJSONInteger(PrimProps, 'electrical', PinObj.Electrical);
                                    AddJSONInteger(PrimProps, 'orientation', PinObj.Orientation);
                                    AddJSONNumber(PrimProps, 'x', CoordToMils(PinObj.Location.X));
                                    AddJSONNumber(PrimProps, 'y', CoordToMils(PinObj.Location.Y));
                                    AddJSONNumber(PrimProps, 'length', CoordToMils(PinObj.PinLength));
                                    AddJSONBoolean(PrimProps, 'show_name', PinObj.ShowName);
                                    AddJSONBoolean(PrimProps, 'show_designator', PinObj.ShowDesignator);
                                    AddJSONProperty(PrimProps, 'description', PinObj.Description);
                                    AddJSONProperty(PrimProps, 'symbol_inside', IeeeSymbolName(PinObj.Symbol_Inner));
                                    AddJSONProperty(PrimProps, 'symbol_inside_edge', IeeeSymbolName(PinObj.Symbol_InnerEdge));
                                    AddJSONProperty(PrimProps, 'symbol_outside_edge', IeeeSymbolName(PinObj.Symbol_OuterEdge));
                                    AddJSONProperty(PrimProps, 'symbol_outside', IeeeSymbolName(PinObj.Symbol_Outer));
                                    AddPinParametersJSON(PrimProps, PinObj);
                                    AddPinFunctionsJSON(PrimProps, PinObj);
                                end;
                                eRectangle:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'rectangle');
                                    AddJSONNumber(PrimProps, 'x1', CoordToMils(Prim.Location.X));
                                    AddJSONNumber(PrimProps, 'y1', CoordToMils(Prim.Location.Y));
                                    AddJSONNumber(PrimProps, 'x2', CoordToMils(Prim.Corner.X));
                                    AddJSONNumber(PrimProps, 'y2', CoordToMils(Prim.Corner.Y));
                                    AddJSONInteger(PrimProps, 'line_width', Prim.LineWidth);
                                    AddJSONBoolean(PrimProps, 'is_solid', Prim.IsSolid);
                                end;
                                eLine:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'line');
                                    AddJSONNumber(PrimProps, 'x1', CoordToMils(Prim.Location.X));
                                    AddJSONNumber(PrimProps, 'y1', CoordToMils(Prim.Location.Y));
                                    AddJSONNumber(PrimProps, 'x2', CoordToMils(Prim.Corner.X));
                                    AddJSONNumber(PrimProps, 'y2', CoordToMils(Prim.Corner.Y));
                                    AddJSONInteger(PrimProps, 'line_width', Prim.LineWidth);
                                end;
                                ePolyline:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'polyline');
                                    AddJSONInteger(PrimProps, 'line_width', Prim.LineWidth);
                                    AddVerticesProperty(PrimProps, Prim);
                                end;
                                ePolygon:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'polygon');
                                    AddJSONInteger(PrimProps, 'line_width', Prim.LineWidth);
                                    AddJSONBoolean(PrimProps, 'is_solid', Prim.IsSolid);
                                    AddVerticesProperty(PrimProps, Prim);
                                end;
                                eArc:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'arc');
                                    AddJSONNumber(PrimProps, 'cx', CoordToMils(Prim.Location.X));
                                    AddJSONNumber(PrimProps, 'cy', CoordToMils(Prim.Location.Y));
                                    AddJSONNumber(PrimProps, 'radius', CoordToMils(Prim.Radius));
                                    AddJSONNumber(PrimProps, 'start_angle', Prim.StartAngle);
                                    AddJSONNumber(PrimProps, 'end_angle', Prim.EndAngle);
                                    AddJSONInteger(PrimProps, 'line_width', Prim.LineWidth);
                                end;
                                eEllipticalArc:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'elliptical_arc');
                                    AddJSONNumber(PrimProps, 'cx', CoordToMils(Prim.Location.X));
                                    AddJSONNumber(PrimProps, 'cy', CoordToMils(Prim.Location.Y));
                                    AddJSONNumber(PrimProps, 'radius', CoordToMils(Prim.Radius));
                                    AddJSONNumber(PrimProps, 'secondary_radius', CoordToMils(Prim.SecondaryRadius));
                                    AddJSONNumber(PrimProps, 'start_angle', Prim.StartAngle);
                                    AddJSONNumber(PrimProps, 'end_angle', Prim.EndAngle);
                                    AddJSONInteger(PrimProps, 'line_width', Prim.LineWidth);
                                end;
                                eEllipse:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'ellipse');
                                    AddJSONNumber(PrimProps, 'cx', CoordToMils(Prim.Location.X));
                                    AddJSONNumber(PrimProps, 'cy', CoordToMils(Prim.Location.Y));
                                    AddJSONNumber(PrimProps, 'radius', CoordToMils(Prim.Radius));
                                    AddJSONNumber(PrimProps, 'secondary_radius', CoordToMils(Prim.SecondaryRadius));
                                    AddJSONBoolean(PrimProps, 'is_solid', Prim.IsSolid);
                                    AddJSONInteger(PrimProps, 'line_width', Prim.LineWidth);
                                end;
                                eBezier:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'bezier');
                                    AddJSONInteger(PrimProps, 'line_width', Prim.LineWidth);
                                    AddVerticesProperty(PrimProps, Prim);
                                end;
                                ePie:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'pie');
                                    AddJSONNumber(PrimProps, 'cx', CoordToMils(Prim.Location.X));
                                    AddJSONNumber(PrimProps, 'cy', CoordToMils(Prim.Location.Y));
                                    AddJSONNumber(PrimProps, 'radius', CoordToMils(Prim.Radius));
                                    AddJSONNumber(PrimProps, 'start_angle', Prim.StartAngle);
                                    AddJSONNumber(PrimProps, 'end_angle', Prim.EndAngle);
                                    AddJSONBoolean(PrimProps, 'is_solid', Prim.IsSolid);
                                    AddJSONInteger(PrimProps, 'line_width', Prim.LineWidth);
                                end;
                                eRoundRectangle:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'round_rectangle');
                                    AddJSONNumber(PrimProps, 'x1', CoordToMils(Prim.Location.X));
                                    AddJSONNumber(PrimProps, 'y1', CoordToMils(Prim.Location.Y));
                                    AddJSONNumber(PrimProps, 'x2', CoordToMils(Prim.Corner.X));
                                    AddJSONNumber(PrimProps, 'y2', CoordToMils(Prim.Corner.Y));
                                    AddJSONNumber(PrimProps, 'corner_x_radius', CoordToMils(Prim.CornerXRadius));
                                    AddJSONNumber(PrimProps, 'corner_y_radius', CoordToMils(Prim.CornerYRadius));
                                    AddJSONInteger(PrimProps, 'line_width', Prim.LineWidth);
                                    AddJSONBoolean(PrimProps, 'is_solid', Prim.IsSolid);
                                end;
                                eLabel:
                                begin
                                    AddJSONProperty(PrimProps, 'type', 'label');
                                    AddJSONProperty(PrimProps, 'text', Prim.Text);
                                    AddJSONNumber(PrimProps, 'x', CoordToMils(Prim.Location.X));
                                    AddJSONNumber(PrimProps, 'y', CoordToMils(Prim.Location.Y));
                                end;
                            eParameter:
                                AddJSONProperty(PrimProps, 'type', '');
                            eDesignator:
                                AddJSONProperty(PrimProps, 'type', '');
                            // Footprint/model links are metadata, not drawn
                            // graphics - excluded like parameters
                            eImplementation:
                                AddJSONProperty(PrimProps, 'type', '');
                            eImplementationMap:
                                AddJSONProperty(PrimProps, 'type', '');
                            else
                            begin
                                // Surface unknown graphic types instead of
                                // hiding them - the object_id identifies them
                                AddJSONProperty(PrimProps, 'type', 'unknown');
                                AddJSONInteger(PrimProps, 'object_id', Prim.ObjectId);
                            end;
                            end;

                            if (PrimProps.Count > 0) then
                            begin
                                // Skip parameters/designator
                                if (Pos('"type": ""', PrimProps[0]) = 0) then
                                begin
                                    // Unknown object kinds may not expose
                                    // OwnerPartId (they are not standard
                                    // graphical objects) - do not touch it
                                    if (Pos('"type": "unknown"', PrimProps[0]) = 0) then
                                        AddJSONInteger(PrimProps, 'owner_part_id', Prim.OwnerPartId);
                                    PrimsArray.Add(BuildJSONObject(PrimProps, 1));
                                end;
                            end;
                          except
                            PrimProps.Clear;
                            AddJSONProperty(PrimProps, 'type', 'unreadable');
                            PrimsArray.Add(BuildJSONObject(PrimProps, 1));
                          end;
                        finally
                            PrimProps.Free;
                        end;

                        Prim := PrimIterator.NextSchObject;
                    end;
                    LibComp.SchIterator_Destroy(PrimIterator);

                    SymProps.Add(BuildJSONArray(PrimsArray, 'primitives', 1));

                    if (SymbolName = '*') then
                        SymbolsArray.Add(BuildJSONObject(SymProps, 1))
                    else
                        for i := 0 to SymProps.Count - 1 do
                            ResultProps.Add(SymProps[i]);
                finally
                    SymProps.Free;
                    PrimsArray.Free;
                end;
            end;

            LibComp := LibIterator.NextSchObject;
        end;

        CurrentLib.SchIterator_Destroy(LibIterator);

        if (SymbolName = '') or (SymbolName = '*') then
        begin
            AddJSONInteger(ResultProps, 'symbol_count', SymbolsArray.Count);
            ResultProps.Add(BuildJSONArray(SymbolsArray, 'symbols', 1));
        end
        else if not Found then
        begin
            Result := 'ERROR: Symbol not found in library: ' + SymbolName;
            Exit;
        end;

        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONObject(ResultProps);
            Result := WriteJSONToFile(OutputLines, ROOT_DIR + '\temp_symbol_primitives.json');
        finally
            OutputLines.Free;
        end;
    finally
        ResultProps.Free;
        SymbolsArray.Free;
    end;
end;

// Function to get all schematic component data
function GetSchematicData(ROOT_DIR: String): String;
var
    Project     : IProject;
    Doc         : IDocument;
    CurrentSch  : ISch_Document;
    Iterator    : ISch_Iterator;
    PIterator   : ISch_Iterator;
    Component   : ISch_Component;
    Parameter, NextParameter : ISch_Parameter;
    Rect        : TCoordRect;
    ComponentsArray : TStringList;
    CompProps   : TStringList;
    ParamsProps : TStringList;
    OutputLines : TStringList;
    Designator, Sheet, ParameterName, ParameterValue : String;
    x, y, width, height, rotation : String;
    left, right, top, bottom : String;
    i : Integer;
    SchematicCount, ComponentCount : Integer;
begin
    Result := '';

    // Retrieve the current project
    Project := GetWorkspace.DM_FocusedProject;
    If (Project = Nil) Then
    begin
        // Never a ShowMessage: it would block the bridge until someone clicks OK
        Result := 'ERROR: No project is currently open';
        Exit;
    end;

    // Create array for components
    ComponentsArray := TStringList.Create;
    
    try
        // Count the number of schematic documents
        SchematicCount := 0;
        For i := 0 to Project.DM_LogicalDocumentCount - 1 Do
        Begin
            Doc := Project.DM_LogicalDocuments(i);
            If Doc.DM_DocumentKind = 'SCH' Then
                SchematicCount := SchematicCount + 1;
        End;

        // Process each schematic document
        ComponentCount := 0;
        For i := 0 to Project.DM_LogicalDocumentCount - 1 Do
        Begin
            Doc := Project.DM_LogicalDocuments(i);
            If Doc.DM_DocumentKind = 'SCH' Then
            Begin
                // Open the schematic document
                Client.OpenDocument('SCH', Doc.DM_FullPath);
                CurrentSch := SchServer.GetSchDocumentByPath(Doc.DM_FullPath);

                If (CurrentSch <> Nil) Then
                Begin
                    // Get schematic components
                    Iterator := CurrentSch.SchIterator_Create;
                    Iterator.AddFilter_ObjectSet(MkSet(eSchComponent));

                    Component := Iterator.FirstSchObject;
                    While (Component <> Nil) Do
                    Begin
                        // Create component properties
                        CompProps := TStringList.Create;
                        
                        try
                            // Get basic component properties
                            Designator := Component.Designator.Text;
                            Sheet := Doc.DM_FullPath;

                            // Get position, dimensions and rotation
                            x := FloatToStr(CoordToMils(Component.Location.X));
                            y := FloatToStr(CoordToMils(Component.Location.Y));

                            Rect := Component.BoundingRectangle;
                            left := FloatToStr(CoordToMils(Rect.Left));
                            right := FloatToStr(CoordToMils(Rect.Right));
                            top := FloatToStr(CoordToMils(Rect.Top));
                            bottom := FloatToStr(CoordToMils(Rect.Bottom));

                            width := FloatToStr(CoordToMils(Rect.Right - Rect.Left));
                            height := FloatToStr(CoordToMils(Rect.Bottom - Rect.Top));

                            If Component.Orientation = eRotate0 Then
                                rotation := '0'
                            Else If Component.Orientation = eRotate90 Then
                                rotation := '90'
                            Else If Component.Orientation = eRotate180 Then
                                rotation := '180'
                            Else If Component.Orientation = eRotate270 Then
                                rotation := '270'
                            Else
                                rotation := '0';

                            // Add component properties
                            AddJSONProperty(CompProps, 'designator', Designator);
                            AddJSONProperty(CompProps, 'sheet', Sheet);
                            AddJSONNumber(CompProps, 'schematic_x', StrToFloat(x));
                            AddJSONNumber(CompProps, 'schematic_y', StrToFloat(y));
                            AddJSONNumber(CompProps, 'schematic_width', StrToFloat(width));
                            AddJSONNumber(CompProps, 'schematic_height', StrToFloat(height));
                            AddJSONNumber(CompProps, 'schematic_rotation', StrToFloat(rotation));
                            
                            // Get parameters
                            ParamsProps := TStringList.Create;
                            try
                                // Create parameter iterator
                                PIterator := Component.SchIterator_Create;
                                PIterator.AddFilter_ObjectSet(MkSet(eParameter));

                                Parameter := PIterator.FirstSchObject;
                                
                                // Process all parameters
                                while (Parameter <> nil) do
                                begin
                                    // Get this parameter's info
                                    ParameterName := Parameter.Name;
                                    ParameterValue := Parameter.Text;

                                    // Add parameter to the list
                                    AddJSONProperty(ParamsProps, ParameterName, ParameterValue);
                                    
                                    // Move to next parameter
                                    Parameter := PIterator.NextSchObject;
                                end;

                                Component.SchIterator_Destroy(PIterator);
                                
                                // Add parameters to component
                                CompProps.Add('"parameters": ' + BuildJSONObject(ParamsProps, 2));
                                
                                // Add to components array
                                ComponentsArray.Add(BuildJSONObject(CompProps, 1));
                                ComponentCount := ComponentCount + 1;
                            finally
                                ParamsProps.Free;
                            end;
                        finally
                            CompProps.Free;
                        end;

                        // Move to next component
                        Component := Iterator.NextSchObject;
                    End;

                    CurrentSch.SchIterator_Destroy(Iterator);
                End;
            End;
        End;
        
        // Build the final JSON array
        OutputLines := TStringList.Create;
        try
            OutputLines.Text := BuildJSONArray(ComponentsArray);
            Result := WriteJSONToFile(OutputLines, ROOT_DIR+'temp_schematic_data.json');
        finally
            OutputLines.Free;
        end;
    finally
        ComponentsArray.Free;
    end;
end;


{..............................................................................}
{ Circuit builder                                                              }
{                                                                              }
{ Builds a wired schematic from a spec file. dev/SCHEMATIC_CONVENTIONS.md holds }
{ the drafting rules the spec is expected to already satisfy - this code places }
{ what it is told and reports what it did; it does not lay out.                 }
{                                                                              }
{ Spec records (pipe-delimited, one per line). Coordinates are Altium coords  }
{ (10000 per mil), not mils: whole mils miss a metric grid, and a wire a few  }
{ microns out of level turns diagonal when the part is dragged.               }
{   PART|desig|symlib|symbol|designitemid|x|y|orient|mirror                     }
{   COMMENT|t   DESCRIPTION|t   FOOTPRINT|n   PARAM|name|value                  }
{   WIRE|x1|y1|x2|y2[|...]      JUNCTION|x|y                                    }
{   NETLABEL|x|y|orient|text    POWER|x|y|orient|style|text|shownetname         }
{   NOTE|x|y|text                                                               }
{ pin_map.txt gives each pin's connection point in coords too.                }
{                                                                              }
{ Uses LOCAL variables throughout, deliberately. The dev sandbox shares scratch }
{ variables between blocks and that silently corrupted results three separate   }
{ times - a loop counter overwriting a stored coordinate yields plausible wrong }
{ output rather than an error.                                                  }
{..............................................................................}

// Absolute electrical connection point of a pin. Pin.Location is the end
// attached to the BODY; the hot end is PinLength further along the pin's
// orientation. Verified 119:0 against a hand-wired production sheet.
// In coords, not mils: rounding to mils misplaces pins of metric symbols.
procedure GetPinHotEnd(Pin: ISch_Pin; var HotX: Integer; var HotY: Integer);
var
    PinLen : Integer;
begin
    HotX := Pin.Location.X;
    HotY := Pin.Location.Y;
    PinLen := Pin.PinLength;
    if      (Pin.Orientation = 0) then HotX := HotX + PinLen
    else if (Pin.Orientation = 1) then HotY := HotY + PinLen
    else if (Pin.Orientation = 2) then HotX := HotX - PinLen
    else if (Pin.Orientation = 3) then HotY := HotY - PinLen;
end;

// Body extent EXCLUDING parameter text. Component.BoundingRectangle includes
// the text, so anchoring text to it feeds back on itself and walks the block
// off the sheet.
procedure GetComponentBody(Comp: ISch_Component; var BodyL: Integer; var BodyR: Integer; var BodyT: Integer);
var
    Iter : ISch_Iterator;
    Prim : ISch_GraphicalObject;
    Rect : IDispatch;
begin
    BodyL := 999999;
    BodyR := -999999;
    BodyT := -999999;
    Iter := Comp.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(ePin, eLine, eRectangle, eArc, ePolyline, eEllipse));
    Prim := Iter.FirstSchObject;
    while (Prim <> nil) do
    begin
        Rect := Prim.BoundingRectangle;
        if (CoordToMils(Rect.Left)  < BodyL) then BodyL := CoordToMils(Rect.Left);
        if (CoordToMils(Rect.Right) > BodyR) then BodyR := CoordToMils(Rect.Right);
        if (CoordToMils(Rect.Top)   > BodyT) then BodyT := CoordToMils(Rect.Top);
        Prim := Iter.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iter);
end;

// Apply harvested parameter placement to one component. Harvested offsets are
// relative SPACING from a reference sheet; the block is translated to clear the
// body and sit below the topmost pin, so it stays together on one side of any
// rail instead of straddling it. Justification is what aligns the column.
procedure StyleComponentText(Comp: ISch_Component; Placement: TStringList);
var
    LibRef, Rec, PName : String;
    i, MaxDy, AnchorX, BlockTop, Just, TextY : Integer;
    BodyL, BodyR, BodyT : Integer;
    Found, ExactPose : Boolean;
    Iter : ISch_Iterator;
    Param : ISch_Parameter;
begin
    LibRef := Comp.LibReference;

    // Prefer a record harvested from a part in the SAME pose. Its offsets are
    // then literal - a reference sheet may put a horizontal resistor's four
    // fields at the four corners, which is not a stack and must not be
    // re-flowed.
    ExactPose := False;
    Found := False;
    MaxDy := -999999;
    for i := 0 to Placement.Count - 1 do
        if (GetFieldFromPipeString(Placement[i], 1) = LibRef) then
        begin
            Found := True;
            if (StrToInt(GetFieldFromPipeString(Placement[i], 2)) = Comp.Orientation) then
                ExactPose := True;
            if (StrToInt(GetFieldFromPipeString(Placement[i], 5)) > MaxDy) then
                MaxDy := StrToInt(GetFieldFromPipeString(Placement[i], 5));
        end;
    if not Found then Exit;

    GetComponentBody(Comp, BodyL, BodyR, BodyT);
    BlockTop := BodyT - 100;

    Iter := Comp.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(eParameter));
    Param := Iter.FirstSchObject;
    while (Param <> nil) do
    begin
        Param.IsHidden := True;
        Param := Iter.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iter);

    for i := 0 to Placement.Count - 1 do
    begin
        Rec := Placement[i];
        if (GetFieldFromPipeString(Rec, 1) = LibRef) and
           ((not ExactPose) or (StrToInt(GetFieldFromPipeString(Rec, 2)) = Comp.Orientation)) then
        begin
            PName := GetFieldFromPipeString(Rec, 3);
            Just  := StrToInt(GetFieldFromPipeString(Rec, 6));
            // Placement is harvested per LibReference, but the reference part
            // may have been ROTATED while this one is not. Beside-the-body only
            // works for a vertical part; on a horizontal one it lands exactly
            // where the wire leaves the end pin. So stack the block ABOVE a
            // horizontal part and beside a vertical one.
            if ExactPose then
            begin
                // Same pose as the reference: offsets are literal.
                AnchorX := CoordToMils(Comp.Location.X) + StrToInt(GetFieldFromPipeString(Rec, 4));
                TextY   := CoordToMils(Comp.Location.Y) + StrToInt(GetFieldFromPipeString(Rec, 5));

                // ...unless the anchor lands ON the body. Offsets such as a
                // resistor's -100 / +600 sit clear of its body; dx=0 on a
                // rotated capacitor is the middle of its plates. Push those
                // clear, keeping dy.
                if (AnchorX >= BodyL) and (AnchorX <= BodyR) then
                    if (Just = 2) or (Just = 5) or (Just = 8) then
                        AnchorX := BodyL - 50
                    else
                        AnchorX := BodyR + 50;
            end
            else
            begin
                // No reference in this pose - fall back to a column beside the
                // body, keeping the harvested spacing and justification.
                if (Just = 2) or (Just = 5) or (Just = 8) then
                    AnchorX := BodyL - 50
                else
                    AnchorX := BodyR + 50;
                TextY := BlockTop - (MaxDy - StrToInt(GetFieldFromPipeString(Rec, 5)));
            end;

            if (PName = 'DESIGNATOR') then
            begin
                Comp.Designator.Autoposition := False;
                Comp.Designator.Orientation := StrToInt(GetFieldFromPipeString(Rec, 7));
                Comp.Designator.Justification := Just;
                Comp.Designator.MoveToXY(MilsToCoord(AnchorX), MilsToCoord(TextY));
            end
            else
            begin
                Iter := Comp.SchIterator_Create;
                Iter.AddFilter_ObjectSet(MkSet(eParameter));
                Param := Iter.FirstSchObject;
                while (Param <> nil) do
                begin
                    if (UpperCase(Param.Name) = UpperCase(PName)) then
                    begin
                        Param.IsHidden := False;
                        Param.Autoposition := False;
                        Param.Orientation := StrToInt(GetFieldFromPipeString(Rec, 7));
                        Param.Justification := Just;
                        Param.MoveToXY(MilsToCoord(AnchorX), MilsToCoord(TextY));
                    end;
                    Param := Iter.NextSchObject;
                end;
                Comp.SchIterator_Destroy(Iter);
            end;
        end;
    end;
end;

// A detached copy of a library symbol with all of its primitives. While a
// symbol is the one shown in the library editor, Altium hands its body, pins
// and visible parameters to the library document (their Container is the
// SchLib), and Replicate copies only what the component itself holds - so
// the shown symbol, such as one just made by create_schematic_symbol, was
// placed with no body or pins (issue #22). Copy across what the library
// document holds, and only when the copy came out short.
function ReplicateLibSymbol(Comp: ISch_Component): ISch_Component;
var
    Iter : ISch_Iterator;
    Obj : ISch_GraphicalObject;
    Have, Want : Integer;
begin
    Result := Comp.Replicate;
    // The copy carries the library symbol's unique ID. Left as it is, the
    // first part placed from a symbol has the same ID on every sheet, and
    // two sheets of one project then hold parts with one ID
    Result.UniqueId := GetWorkspace.DM_GenerateUniqueID;
    Want := 0;
    Iter := Comp.SchIterator_Create;
    Obj := Iter.FirstSchObject;
    while (Obj <> nil) do
    begin
        Want := Want + 1;
        Obj := Iter.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iter);
    Have := 0;
    Iter := Result.SchIterator_Create;
    Obj := Iter.FirstSchObject;
    while (Obj <> nil) do
    begin
        Have := Have + 1;
        Obj := Iter.NextSchObject;
    end;
    Result.SchIterator_Destroy(Iter);
    if (Have >= Want) then Exit;

    Iter := Comp.SchIterator_Create;
    Obj := Iter.FirstSchObject;
    while (Obj <> nil) do
    begin
        if (Obj.Container <> nil) and (Obj.Container.ObjectId <> eSchComponent) then
            Result.AddSchObject(Obj.Replicate);
        Obj := Iter.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iter);
end;

function BuildCircuitFromSpec(SpecPath: String; PlacementPath: String): String;
var
    Spec, Placement, PinMap : TStringList;
    TargetDoc, LibDoc : ISch_Document;
    Comp, Found, Replica : ISch_Component;
    Iter, ChildIter : ISch_Iterator;
    Prim, Param, Obj : ISch_GraphicalObject;
    Impl : ISch_Implementation;
    Rec, Kind, CurLib, PName, PVal, Adopted, Missing, Ok : String;
    Proj : IProject;
    i, fld, vtx, PartCount, GfxCount, PinCount : Integer;
    HotX, HotY : Integer;
    Exists : Boolean;
begin
    Result := '{"success": false, "error": "build did not run"}';

    if not FileExists(SpecPath) then
    begin
        Result := '{"success": false, "error": "spec file not found"}';
        Exit;
    end;

    Spec := TStringList.Create;
    Spec.LoadFromFile(SpecPath);
    Placement := TStringList.Create;
    if FileExists(PlacementPath) then Placement.LoadFromFile(PlacementPath);

    // SAFETY: opening a symbol library makes THAT document current. Stray
    // components were once registered into shared libraries on a read-only
    // share exactly that way. Create the target up front, hold it by
    // reference, and verify it is a schematic (32) not a library (33) once.
    GetWorkSpace.DM_CreateNewDocument('SCH');
    TargetDoc := SchServer.GetCurrentSchDocument;
    if (TargetDoc = nil) then
    begin
        Spec.Free;
        Placement.Free;
        Result := '{"success": false, "error": "could not create a target schematic"}';
        Exit;
    end;
    if (TargetDoc.ObjectID <> 32) then
    begin
        Spec.Free;
        Placement.Free;
        Result := '{"success": false, "error": "target is not a schematic - refusing to build"}';
        Exit;
    end;

    // DM_CreateNewDocument attaches the new sheet to the FOCUSED PROJECT, so
    // generated sheets were being silently adopted into the user's design -
    // they showed up as [13]/[14] in Base.PrjPcb instead of under Free
    // Documents. A generated sheet must not modify an existing project
    // unless the caller asks for that, so detach it again.
    Adopted := '';
    Proj := GetWorkspace.DM_FocusedProject;
    if (Proj <> nil) then
        if (Pos('Free Documents', Proj.DM_ProjectFileName) = 0) then
        begin
            Adopted := Proj.DM_ProjectFileName;
            Proj.DM_RemoveSourceDocument(TargetDoc.DocumentName);
        end;

    SchServer.ProcessControl.PreProcess(TargetDoc, '');
    Comp := nil;
    CurLib := '';
    Missing := '';
    PartCount := 0;
    GfxCount := 0;

    for i := 0 to Spec.Count - 1 do
    begin
        Rec := Spec[i];
        Kind := GetFieldFromPipeString(Rec, 0);

        if (Kind = 'PART') then
        begin
            if (GetFieldFromPipeString(Rec, 2) <> CurLib) then
            begin
                CurLib := GetFieldFromPipeString(Rec, 2);
                OpenLibraryDocument('SchLib', CurLib);
                Sleep(700);
            end;
            LibDoc := SchServer.GetCurrentSchDocument;

            Found := nil;
            Iter := LibDoc.SchLibIterator_Create;
            Iter.AddFilter_ObjectSet(MkSet(eSchComponent));
            Prim := Iter.FirstSchObject;
            while (Prim <> nil) do
            begin
                if (Prim.LibReference = GetFieldFromPipeString(Rec, 3)) then Found := Prim;
                Prim := Iter.NextSchObject;
            end;
            LibDoc.SchIterator_Destroy(Iter);

            if (Found = nil) then
            begin
                // Report it: skipping silently gave an empty sheet that
                // claimed success (issue #19)
                Comp := nil;
                if (Missing <> '') then Missing := Missing + ', ';
                Missing := Missing + '"' + JSONEscapeString(GetFieldFromPipeString(Rec, 1) + ': ' +
                    GetFieldFromPipeString(Rec, 3) + ' not found in ' + CurLib) + '"';
            end
            else
            begin
                Replica := ReplicateLibSymbol(Found);
                Replica.Designator.Text := GetFieldFromPipeString(Rec, 1);
                Replica.DesignItemID    := GetFieldFromPipeString(Rec, 4);
                Replica.Orientation     := StrToInt(GetFieldFromPipeString(Rec, 7));

                TargetDoc.RegisterSchObjectInContainer(Replica);
                SchServer.RobotManager.SendMessage(TargetDoc.I_ObjectAddress, c_BroadCast,
                    SCHM_PrimitiveRegistration, Replica.I_ObjectAddress);

                // Mirror is the editor's X key. IsMirrored is a display flag
                // only - it sets True and leaves the pin coordinates alone.
                if (GetFieldFromPipeString(Rec, 8) = '1') then
                    Replica.Mirror(Replica.Location);

                // MoveByXY, not Location, so child text travels with the part
                Replica.MoveByXY(
                    StrToInt(GetFieldFromPipeString(Rec, 5)) - Replica.Location.X,
                    StrToInt(GetFieldFromPipeString(Rec, 6)) - Replica.Location.Y);

                Comp := Replica;
                PartCount := PartCount + 1;
            end;
        end

        else if (Kind = 'COMMENT') then
        begin
            if (Comp <> nil) then Comp.Comment.Text := GetFieldFromPipeString(Rec, 1);
        end

        else if (Kind = 'DESCRIPTION') then
        begin
            if (Comp <> nil) then Comp.ComponentDescription := GetFieldFromPipeString(Rec, 1);
        end

        else if (Kind = 'FOOTPRINT') then
        begin
            if (Comp <> nil) then
            begin
                Impl := Comp.AddSchImplementation;
                Impl.ModelName := GetFieldFromPipeString(Rec, 1);
                Impl.ModelType := 'PCBLIB';
                Impl.IsCurrent := True;
                Impl.UseComponentLibrary := True;
            end;
        end

        else if (Kind = 'PARAM') then
        begin
            if (Comp <> nil) then
            begin
                PName := GetFieldFromPipeString(Rec, 1);
                PVal  := GetFieldFromPipeString(Rec, 2);
                Exists := False;
                ChildIter := Comp.SchIterator_Create;
                ChildIter.AddFilter_ObjectSet(MkSet(eParameter));
                Param := ChildIter.FirstSchObject;
                while (Param <> nil) do
                begin
                    if (UpperCase(Param.Name) = UpperCase(PName)) then
                    begin
                        Param.Text := PVal;
                        Exists := True;
                    end;
                    Param := ChildIter.NextSchObject;
                end;
                Comp.SchIterator_Destroy(ChildIter);

                if not Exists then
                begin
                    Param := SchServer.SchObjectFactory(eParameter, eCreate_Default);
                    Param.Name := PName;
                    Param.Text := PVal;
                    Param.ParamType := eParameterType_String;
                    Param.ReadOnlyState := eReadOnly_None;
                    Param.IsHidden := True;
                    Comp.AddSchObject(Param);
                    SchServer.RobotManager.SendMessage(Comp.I_ObjectAddress, c_BroadCast,
                        SCHM_PrimitiveRegistration, Param.I_ObjectAddress);
                end;
            end;
        end

        else if (Kind = 'WIRE') then
        begin
            Obj := SchServer.SchObjectFactory(eWire, eCreate_GlobalCopy);
            Obj.Location := Point(StrToInt(GetFieldFromPipeString(Rec, 1)),
                                  StrToInt(GetFieldFromPipeString(Rec, 2)));
            fld := 1;
            vtx := 0;
            while (GetFieldFromPipeString(Rec, fld) <> '') do
            begin
                vtx := vtx + 1;
                Obj.InsertVertex := vtx;
                Obj.SetState_Vertex(vtx,
                    Point(StrToInt(GetFieldFromPipeString(Rec, fld)),
                          StrToInt(GetFieldFromPipeString(Rec, fld + 1))));
                fld := fld + 2;
            end;
            TargetDoc.RegisterSchObjectInContainer(Obj);
            SchServer.RobotManager.SendMessage(TargetDoc.I_ObjectAddress, c_BroadCast,
                SCHM_PrimitiveRegistration, Obj.I_ObjectAddress);
            GfxCount := GfxCount + 1;
        end

        else if (Kind = 'JUNCTION') then
        begin
            Obj := SchServer.SchObjectFactory(eJunction, eCreate_GlobalCopy);
            Obj.Location := Point(StrToInt(GetFieldFromPipeString(Rec, 1)),
                                  StrToInt(GetFieldFromPipeString(Rec, 2)));
            TargetDoc.RegisterSchObjectInContainer(Obj);
            SchServer.RobotManager.SendMessage(TargetDoc.I_ObjectAddress, c_BroadCast,
                SCHM_PrimitiveRegistration, Obj.I_ObjectAddress);
            GfxCount := GfxCount + 1;
        end

        else if (Kind = 'NETLABEL') then
        begin
            Obj := SchServer.SchObjectFactory(eNetLabel, eCreate_GlobalCopy);
            Obj.Location := Point(StrToInt(GetFieldFromPipeString(Rec, 1)),
                                  StrToInt(GetFieldFromPipeString(Rec, 2)));
            Obj.Orientation := StrToInt(GetFieldFromPipeString(Rec, 3));
            Obj.Text := GetFieldFromPipeString(Rec, 4);
            TargetDoc.RegisterSchObjectInContainer(Obj);
            SchServer.RobotManager.SendMessage(TargetDoc.I_ObjectAddress, c_BroadCast,
                SCHM_PrimitiveRegistration, Obj.I_ObjectAddress);
            GfxCount := GfxCount + 1;
        end

        else if (Kind = 'POWER') then
        begin
            Obj := SchServer.SchObjectFactory(ePowerObject, eCreate_GlobalCopy);
            Obj.Location := Point(StrToInt(GetFieldFromPipeString(Rec, 1)),
                                  StrToInt(GetFieldFromPipeString(Rec, 2)));
            Obj.Orientation := StrToInt(GetFieldFromPipeString(Rec, 3));
            Obj.Style := StrToInt(GetFieldFromPipeString(Rec, 4));
            // NOTE: ShowNetName := False does NOT hide the label - Altium draws
            // it regardless. Keep wires out of the ~300 mil band below a port.
            Obj.ShowNetName := (GetFieldFromPipeString(Rec, 6) = '1');
            Obj.Text := GetFieldFromPipeString(Rec, 5);
            TargetDoc.RegisterSchObjectInContainer(Obj);
            SchServer.RobotManager.SendMessage(TargetDoc.I_ObjectAddress, c_BroadCast,
                SCHM_PrimitiveRegistration, Obj.I_ObjectAddress);
            GfxCount := GfxCount + 1;
        end

        else if (Kind = 'SPORT') then
        begin
            // Sheet port: SPORT|x|y|name|iotype|style|width
            // IOType: 0=unspecified 1=output 2=input 3=bidirectional.
            // Location is the port's connection-side end; wire to it.
            Obj := SchServer.SchObjectFactory(ePort, eCreate_GlobalCopy);
            Obj.Location := Point(StrToInt(GetFieldFromPipeString(Rec, 1)),
                                  StrToInt(GetFieldFromPipeString(Rec, 2)));
            Obj.Name := GetFieldFromPipeString(Rec, 3);
            Obj.IOType := StrToInt(GetFieldFromPipeString(Rec, 4));
            Obj.Style := StrToInt(GetFieldFromPipeString(Rec, 5));
            Obj.Width := StrToInt(GetFieldFromPipeString(Rec, 6));
            TargetDoc.RegisterSchObjectInContainer(Obj);
            SchServer.RobotManager.SendMessage(TargetDoc.I_ObjectAddress, c_BroadCast,
                SCHM_PrimitiveRegistration, Obj.I_ObjectAddress);
            GfxCount := GfxCount + 1;
        end

        else if (Kind = 'NOTE') then
        begin
            Obj := SchServer.SchObjectFactory(eLabel, eCreate_GlobalCopy);
            Obj.Location := Point(StrToInt(GetFieldFromPipeString(Rec, 1)),
                                  StrToInt(GetFieldFromPipeString(Rec, 2)));
            Obj.Text := GetFieldFromPipeString(Rec, 3);
            TargetDoc.RegisterSchObjectInContainer(Obj);
            SchServer.RobotManager.SendMessage(TargetDoc.I_ObjectAddress, c_BroadCast,
                SCHM_PrimitiveRegistration, Obj.I_ObjectAddress);
            GfxCount := GfxCount + 1;
        end;
    end;

    // Parameter text last, once every part is placed.
    if (Placement.Count > 0) then
    begin
        Iter := TargetDoc.SchIterator_Create;
        Iter.AddFilter_ObjectSet(MkSet(eSchComponent));
        Prim := Iter.FirstSchObject;
        while (Prim <> nil) do
        begin
            StyleComponentText(Prim, Placement);
            Prim := Iter.NextSchObject;
        end;
        TargetDoc.SchIterator_Destroy(Iter);
    end;

    SchServer.ProcessControl.PostProcess(TargetDoc, '');
    TargetDoc.GraphicallyInvalidate;

    // Pin map: absolute connection point of every placed pin, so a caller can
    // route from measured coordinates instead of predicting rotated offsets.
    PinMap := TStringList.Create;
    PinCount := 0;
    Iter := TargetDoc.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(eSchComponent));
    Prim := Iter.FirstSchObject;
    while (Prim <> nil) do
    begin
        ChildIter := Prim.SchIterator_Create;
        ChildIter.AddFilter_ObjectSet(MkSet(ePin));
        Param := ChildIter.FirstSchObject;
        while (Param <> nil) do
        begin
            GetPinHotEnd(Param, HotX, HotY);
            PinMap.Add('PIN|' + Prim.Designator.Text + '|' + Param.Name + '|' +
                       IntToStr(HotX) + '|' + IntToStr(HotY));
            PinCount := PinCount + 1;
            Param := ChildIter.NextSchObject;
        end;
        Prim.SchIterator_Destroy(ChildIter);
        Prim := Iter.NextSchObject;
    end;
    TargetDoc.SchIterator_Destroy(Iter);
    PinMap.SaveToFile('C:\Users\Public\altium_mcp\pin_map.txt');
    PinMap.Free;

    if (Missing = '') then Ok := 'true' else Ok := 'false';
    Result := '{"success": ' + Ok + ', "detached_from": "' + Adopted + '", "sheet": "' + TargetDoc.DocumentName +
              '", "parts": ' + IntToStr(PartCount) +
              ', "graphics": ' + IntToStr(GfxCount) +
              ', "pins": ' + IntToStr(PinCount) +
              ', "missing_parts": [' + Missing + ']}';
    Spec.Free;
    Placement.Free;
end;

// The symbol (library component) with this name in a schematic library, or
// nil. SchLibIterator_Create, not SchIterator_Create, works on SchLib documents.
function FindLibSymbol(Lib: ISch_Lib; Name: String): ISch_Component;
var
    Iter : ISch_Iterator;
    Comp : ISch_Component;
begin
    Result := nil;
    Iter := Lib.SchLibIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(eSchComponent));
    Comp := Iter.FirstSchObject;
    while (Comp <> nil) do
    begin
        if (UpperCase(Comp.LibReference) = UpperCase(Name)) then
        begin
            Result := Comp;
            Break;
        end;
        Comp := Iter.NextSchObject;
    end;
    Lib.SchIterator_Destroy(Iter);
end;

// True when a parameter that Owner's iterator returned belongs to Owner
// itself. A symbol's iterator also returns its pins' parameters. While a
// symbol is shown in the library editor, the library document holds its
// visible parameters (their Container is the SchLib) and hands them back
// when another symbol is shown; those still belong to the symbol.
function IsOwnParameter(Param: ISch_Parameter; Owner: ISch_GraphicalObject): Boolean;
begin
    Result := False;
    if (Param.Container = nil) then Exit;
    if (Param.Container.I_ObjectAddress = Owner.I_ObjectAddress) then
        Result := True
    else if (Owner.ObjectId = eSchComponent) then
        Result := (Param.Container.ObjectId = eSchLib);
end;

// A parameter of a symbol or a pin by name (case-insensitive), or nil
function FindChildParameter(Owner: ISch_GraphicalObject; Name: String): ISch_Parameter;
var
    Iter  : ISch_Iterator;
    Param : ISch_Parameter;
begin
    Result := nil;
    Iter := Owner.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(eParameter));
    Param := Iter.FirstSchObject;
    while (Param <> nil) do
    begin
        if (UpperCase(Param.Name) = UpperCase(Name)) and IsOwnParameter(Param, Owner) then
        begin
            Result := Param;
            Break;
        end;
        Param := Iter.NextSchObject;
    end;
    Owner.SchIterator_Destroy(Iter);
end;

// Set a symbol's Comment and whether it is visible. The library editor
// keeps its own copy of the Comment of the symbol it shows and writes that
// copy back to the symbol when it shows another one, so for that symbol the
// copy is set too.
procedure SetSymbolComment(Lib: ISch_Lib; Comp: ISch_Component; Text: String; Visible: Boolean);
var
    Iter : ISch_Iterator;
    LibCopy : ISch_Parameter;
    Prim : ISch_Parameter;
begin
    SchServer.RobotManager.SendMessage(Comp.I_ObjectAddress, c_BroadCast, SCHM_BeginModify, c_NoEventData);
    Comp.Comment.Text := Text;
    Comp.Comment.IsHidden := not Visible;
    SchServer.RobotManager.SendMessage(Comp.I_ObjectAddress, c_BroadCast, SCHM_EndModify, c_NoEventData);

    if (Lib.CurrentSchComponent = nil) then Exit;
    if (Lib.CurrentSchComponent.I_ObjectAddress <> Comp.I_ObjectAddress) then Exit;
    LibCopy := nil;
    Iter := Lib.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(eParameter));
    Prim := Iter.FirstSchObject;
    while (Prim <> nil) do
    begin
        if (UpperCase(Prim.Name) = 'COMMENT') and IsOwnParameter(Prim, Lib) then
            LibCopy := Prim;
        Prim := Iter.NextSchObject;
    end;
    Lib.SchIterator_Destroy(Iter);
    if (LibCopy = nil) then Exit;
    SchServer.RobotManager.SendMessage(LibCopy.I_ObjectAddress, c_BroadCast, SCHM_BeginModify, c_NoEventData);
    LibCopy.Text := Text;
    LibCopy.IsHidden := not Visible;
    SchServer.RobotManager.SendMessage(LibCopy.I_ObjectAddress, c_BroadCast, SCHM_EndModify, c_NoEventData);
end;

// The bottom-left corner of a symbol's first part, as 'x|y' (coords): the
// extent of its drawn graphics, or of its pins when it has none. Used to
// place parameters below the body. Taken from the geometry, not the
// bounding rectangles, which include line widths and so land off grid.
function SymbolBodyCorner(Comp: ISch_Component): String;
var
    Iter    : ISch_Iterator;
    Prim    : ISch_GraphicalObject;
    ObjId   : Integer;
    Pass, V : Integer;
    Found   : Boolean;
    Use     : Boolean;
    MinX    : Integer;
    MinY    : Integer;
    PX, PY  : Integer;
begin
    Found := False;
    MinX := 0;
    MinY := 0;
    for Pass := 1 to 2 do
    begin
        if not Found then
        begin
            Iter := Comp.SchIterator_Create;
            // Only what is measured below: a footprint model (implementation)
            // has no OwnerPartId, and reading it failed every edit of a
            // symbol that has one
            Iter.AddFilter_ObjectSet(MkSet(ePin, eRectangle, eRoundRectangle, eLine, ePolyline, ePolygon,
                                           eBezier, eArc, ePie, eEllipticalArc, eEllipse));
            Prim := Iter.FirstSchObject;
            while (Prim <> nil) do
            begin
                // Pass 1: the drawn body; pass 2: the pins (Location is
                // the end at the body)
                ObjId := Prim.ObjectId;
                Use := False;
                if (Prim.OwnerPartId <= 1) then
                begin
                    if (Pass = 2) then
                    begin
                        if (ObjId = ePin) then
                        begin
                            Use := True;
                            PX := Prim.Location.X;
                            PY := Prim.Location.Y;
                        end;
                    end
                    else if (ObjId = eRectangle) or (ObjId = eRoundRectangle) or (ObjId = eLine) then
                    begin
                        Use := True;
                        PX := Prim.Location.X;
                        PY := Prim.Location.Y;
                        if (Prim.Corner.X < PX) then PX := Prim.Corner.X;
                        if (Prim.Corner.Y < PY) then PY := Prim.Corner.Y;
                    end
                    else if (ObjId = ePolyline) or (ObjId = ePolygon) or (ObjId = eBezier) then
                    begin
                        for V := 1 to Prim.VerticesCount do
                        begin
                            if (not Use) or (Prim.Vertex[V].X < PX) then PX := Prim.Vertex[V].X;
                            if (not Use) or (Prim.Vertex[V].Y < PY) then PY := Prim.Vertex[V].Y;
                            Use := True;
                        end;
                    end
                    else if (ObjId = eArc) or (ObjId = ePie) then
                    begin
                        Use := True;
                        PX := Prim.Location.X - Prim.Radius;
                        PY := Prim.Location.Y - Prim.Radius;
                    end
                    else if (ObjId = eEllipticalArc) or (ObjId = eEllipse) then
                    begin
                        Use := True;
                        PX := Prim.Location.X - Prim.Radius;
                        PY := Prim.Location.Y - Prim.SecondaryRadius;
                    end;
                end;
                if Use then
                begin
                    if (not Found) or (PX < MinX) then MinX := PX;
                    if (not Found) or (PY < MinY) then MinY := PY;
                    Found := True;
                end;
                Prim := Iter.NextSchObject;
            end;
            Comp.SchIterator_Destroy(Iter);
        end;
    end;
    Result := IntToStr(MinX) + '|' + IntToStr(MinY);
end;

// Apply edit records to a symbol, as one undo step:
//   COMMENT|<text>[|<visible 1/0>]               set the Comment (hidden unless visible is 1)
//   DESCRIPTION|<text>                           set the Description
//   SYMPARAM|<name>|<value>|<visible 1/0>[|x|y[|justification[|font name:size]]]
//                                                add or replace a symbol parameter;
//                                                one the tool positions gets
//                                                Autoposition off, so it stays put
//   DESIGNATOR|<text>[|x|y[|justification[|font name:size[|autoposition 1/0]]]]
//                                                change the reference designator;
//                                                empty fields keep the current value
//   PINPARAM|<pin number>|<name>|<value>         add or replace a hidden pin
//                                                parameter on every pin with that number
//   PINDESC|<pin number>|<text>                  set the Description of every pin with
//                                                that number
//   PINSYMBOL|<pin number>|<edge>|<symbol>       set an IEEE symbol of every pin with that
//                                                number; edge inside, inside_edge,
//                                                outside_edge or outside
//   PINFUNC|<pin number>|<F1>/<F2>/...           replace the Functions list (Properties
//                                                panel > Pin > Functions) of every pin
//                                                with that number, in that order. Only
//                                                used when the spec has the record; no
//                                                pin gets functions from its name. An
//                                                empty list is refused: a script cannot
//                                                clear the list. Altium merges repeated
//                                                names; when the stored list differs,
//                                                it is reported.
// By default, visible symbol parameters without x|y go below the body's
// bottom-left corner, 100 mil apart, in record order. Problems (e.g. no pin with that
// number) are added to Problems as JSON strings. Returns the records applied.
function ApplySymbolEdits(Lib: ISch_Lib; Comp: ISch_Component; Edits: TStringList; Problems: TStringList): Integer;
var
    i, Placed : Integer;
    Line      : String;
    Kind      : String;
    Name      : String;
    Value     : String;
    PinNum    : String;
    Visible   : Boolean;
    Matched   : Boolean;
    Param     : ISch_Parameter;
    Iter      : ISch_Iterator;
    Pin       : ISch_Pin;
    Corner    : String;
    X, Y      : Integer;
    Just      : Integer;
    Sym       : Integer;
    Edge      : String;
    FontID    : Integer;
    FontSpec  : String;
    StoredList : String;
begin
    Result := 0;
    if (Edits.Count = 0) then Exit;
    Corner := SymbolBodyCorner(Comp);
    Placed := 0;

    SchServer.ProcessControl.PreProcess(Lib, '');
    for i := 0 to Edits.Count - 1 do
    begin
        Line := Edits[i];
        Kind := UpperCase(Trim(GetFieldFromPipeString(Line, 0)));
        if (Kind = 'COMMENT') then
        begin
            // Hidden unless the optional visible field is 1
            SetSymbolComment(Lib, Comp, GetFieldFromPipeString(Line, 1),
                             Trim(GetFieldFromPipeString(Line, 2)) = '1');
            Result := Result + 1;
        end
        else if (Kind = 'DESCRIPTION') then
        begin
            SchServer.RobotManager.SendMessage(Comp.I_ObjectAddress, c_BroadCast, SCHM_BeginModify, c_NoEventData);
            Comp.ComponentDescription := GetFieldFromPipeString(Line, 1);
            SchServer.RobotManager.SendMessage(Comp.I_ObjectAddress, c_BroadCast, SCHM_EndModify, c_NoEventData);
            Result := Result + 1;
        end
        else if (Kind = 'DESIGNATOR') then
        begin
            // The symbol's reference designator (not a parameter: it is its
            // own child object). Empty fields keep the current value.
            Value := Trim(GetFieldFromPipeString(Line, 1));
            Just := -1;
            if (Trim(GetFieldFromPipeString(Line, 4)) <> '') then
            begin
                Just := JustificationValue(GetFieldFromPipeString(Line, 4));
                if (Just < 0) then
                    Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': unknown justification ' +
                        Trim(GetFieldFromPipeString(Line, 4)) + ' for DESIGNATOR') + '"');
            end;
            FontID := -1;
            FontSpec := Trim(GetFieldFromPipeString(Line, 5));
            if (FontSpec <> '') then
            begin
                FontID := FontIDFromSpec(FontSpec);
                if (FontID < 0) then
                    Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': font ' + FontSpec +
                        ' for DESIGNATOR is not <font name>:<size>') + '"');
            end;
            Edge := Trim(GetFieldFromPipeString(Line, 6));
            if (Edge <> '') and (Edge <> '0') and (Edge <> '1') then
                Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': DESIGNATOR autoposition is 1 or 0, not ' + Edge) + '"');
            SchServer.RobotManager.SendMessage(Comp.Designator.I_ObjectAddress, c_BroadCast, SCHM_BeginModify, c_NoEventData);
            if (Value <> '') then
                Comp.Designator.Text := Value;
            // Autoposition first: while it is on, Altium puts the designator
            // back where it wants it
            if (Edge = '1') then
                Comp.Designator.Autoposition := True
            else if (Edge = '0') then
                Comp.Designator.Autoposition := False;
            if (Trim(GetFieldFromPipeString(Line, 2)) <> '') and (Trim(GetFieldFromPipeString(Line, 3)) <> '') then
            begin
                // A location only holds with Autoposition off
                if (Edge = '') then
                    Comp.Designator.Autoposition := False;
                Comp.Designator.Location := Point(MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 2)))),
                                                  MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 3)))));
            end
            else if (Trim(GetFieldFromPipeString(Line, 2)) <> '') or (Trim(GetFieldFromPipeString(Line, 3)) <> '') then
                Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': DESIGNATOR needs both x and y, location not changed') + '"');
            if (Just >= 0) then
                Comp.Designator.Justification := Just;
            if (FontID >= 0) then
                Comp.Designator.FontID := FontID;
            SchServer.RobotManager.SendMessage(Comp.Designator.I_ObjectAddress, c_BroadCast, SCHM_EndModify, c_NoEventData);
            Result := Result + 1;
        end
        else if (Kind = 'SYMPARAM') then
        begin
            Name := Trim(GetFieldFromPipeString(Line, 1));
            Value := GetFieldFromPipeString(Line, 2);
            Visible := (Trim(GetFieldFromPipeString(Line, 3)) = '1');
            // Optional justification; omitted keeps the parameter's own
            Just := -1;
            if (Trim(GetFieldFromPipeString(Line, 6)) <> '') then
            begin
                Just := JustificationValue(GetFieldFromPipeString(Line, 6));
                if (Just < 0) then
                    Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': unknown justification ' +
                        Trim(GetFieldFromPipeString(Line, 6)) + ' for SYMPARAM ' + Name) + '"');
            end;
            // Optional font as <name>:<size>; omitted keeps the parameter's own
            FontID := -1;
            FontSpec := Trim(GetFieldFromPipeString(Line, 7));
            if (FontSpec <> '') then
            begin
                FontID := FontIDFromSpec(FontSpec);
                if (FontID < 0) then
                    Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': font ' + FontSpec +
                        ' for SYMPARAM ' + Name + ' is not <font name>:<size>') + '"');
            end;
            if (Trim(GetFieldFromPipeString(Line, 4)) <> '') then
            begin
                X := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 4))));
                Y := MilsToCoord(SafeStrToFloat(Trim(GetFieldFromPipeString(Line, 5))));
            end
            else
            begin
                if Visible then
                    Placed := Placed + 1;
                X := StrToInt(GetFieldFromPipeString(Corner, 0));
                Y := StrToInt(GetFieldFromPipeString(Corner, 1)) - MilsToCoord(100) * Placed;
            end;
            Param := FindChildParameter(Comp, Name);
            if (Param = nil) then
            begin
                Param := SchServer.SchObjectFactory(eParameter, eCreate_Default);
                Param.Name := Name;
                Param.Text := Value;
                Param.IsHidden := not Visible;
                Param.ShowName := False;
                // Autoposition would let Altium re-stack the parameter away
                // from the location given here
                Param.Autoposition := False;
                Param.Location := Point(X, Y);
                if (Just >= 0) then
                    Param.Justification := Just;
                if (FontID >= 0) then
                    Param.FontID := FontID;
                Comp.AddSchObject(Param);
                SchServer.RobotManager.SendMessage(Comp.I_ObjectAddress, c_BroadCast, SCHM_PrimitiveRegistration, Param.I_ObjectAddress);
            end
            else
            begin
                SchServer.RobotManager.SendMessage(Param.I_ObjectAddress, c_BroadCast, SCHM_BeginModify, c_NoEventData);
                Param.Text := Value;
                Param.IsHidden := not Visible;
                if Visible or (Trim(GetFieldFromPipeString(Line, 4)) <> '') then
                begin
                    Param.Autoposition := False;
                    Param.Location := Point(X, Y);
                end;
                if (Just >= 0) then
                    Param.Justification := Just;
                if (FontID >= 0) then
                    Param.FontID := FontID;
                SchServer.RobotManager.SendMessage(Param.I_ObjectAddress, c_BroadCast, SCHM_EndModify, c_NoEventData);
            end;
            Result := Result + 1;
        end
        else if (Kind = 'PINFUNC') then
        begin
            PinNum := Trim(GetFieldFromPipeString(Line, 1));
            Value := NormalizePinFunctions(GetFieldFromPipeString(Line, 2));
            Matched := False;
            StoredList := '';
            if (Value = '') then
                Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': PINFUNC for pin ' + PinNum +
                    ' lists no functions. A script cannot clear a pin''s functions; clear them in the Properties panel') + '"')
            else
            begin
                Iter := Comp.SchIterator_Create;
                Iter.AddFilter_ObjectSet(MkSet(ePin));
                Pin := Iter.FirstSchObject;
                while (Pin <> nil) do
                begin
                    if (Pin.Designator = PinNum) then
                    begin
                        Matched := True;
                        SchServer.RobotManager.SendMessage(Pin.I_ObjectAddress, c_BroadCast, SCHM_BeginModify, c_NoEventData);
                        SetPinFunctions(Pin, Value);
                        SchServer.RobotManager.SendMessage(Pin.I_ObjectAddress, c_BroadCast, SCHM_EndModify, c_NoEventData);
                        StoredList := PinFunctionsText(Pin);
                    end;
                    Pin := Iter.NextSchObject;
                end;
                Comp.SchIterator_Destroy(Iter);
                if not Matched then
                    Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': no pin ' + PinNum + ' for PINFUNC') + '"')
                else
                begin
                    Result := Result + 1;
                    if (StoredList <> Value) then
                        Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': pin ' + PinNum + ' stored the functions ' +
                            StoredList + ', not ' + Value + ' (Altium merges repeated names)') + '"');
                end;
            end;
        end
        else if (Kind = 'PINPARAM') or (Kind = 'PINDESC') or (Kind = 'PINSYMBOL') then
        begin
            PinNum := Trim(GetFieldFromPipeString(Line, 1));
            Name := Trim(GetFieldFromPipeString(Line, 2));
            Value := GetFieldFromPipeString(Line, 3);
            Matched := False;
            Sym := 0;
            Edge := LowerCase(Name);
            if (Kind = 'PINSYMBOL') then
            begin
                Sym := IeeeSymbolValue(Value);
                if (Edge <> 'inside') and (Edge <> 'inside_edge') and (Edge <> 'outside_edge') and (Edge <> 'outside') then
                begin
                    Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': unknown pin edge ' + Name +
                        ' for PINSYMBOL (inside, inside_edge, outside_edge or outside)') + '"');
                    Sym := -1;
                end
                else if (Sym < 0) then
                    Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': unknown IEEE symbol ' + Trim(Value) +
                        ' for PINSYMBOL') + '"');
            end;
            Iter := Comp.SchIterator_Create;
            Iter.AddFilter_ObjectSet(MkSet(ePin));
            Pin := Iter.FirstSchObject;
            while (Pin <> nil) and (Sym >= 0) do
            begin
                if (Pin.Designator = PinNum) and (Kind <> 'PINPARAM') then
                begin
                    Matched := True;
                    SchServer.RobotManager.SendMessage(Pin.I_ObjectAddress, c_BroadCast, SCHM_BeginModify, c_NoEventData);
                    if (Kind = 'PINDESC') then
                        Pin.Description := GetFieldFromPipeString(Line, 2)
                    else if (Edge = 'inside') then
                        Pin.Symbol_Inner := Sym
                    else if (Edge = 'inside_edge') then
                        Pin.Symbol_InnerEdge := Sym
                    else if (Edge = 'outside_edge') then
                        Pin.Symbol_OuterEdge := Sym
                    else
                        Pin.Symbol_Outer := Sym;
                    SchServer.RobotManager.SendMessage(Pin.I_ObjectAddress, c_BroadCast, SCHM_EndModify, c_NoEventData);
                end
                else if (Pin.Designator = PinNum) then
                begin
                    Matched := True;
                    Param := FindChildParameter(Pin, Name);
                    if (Param = nil) then
                    begin
                        Param := SchServer.SchObjectFactory(eParameter, eCreate_Default);
                        Param.Name := Name;
                        Param.Text := Value;
                        Param.IsHidden := True;
                        Param.Location := Pin.Location;
                        Pin.AddSchObject(Param);
                        SchServer.RobotManager.SendMessage(Comp.I_ObjectAddress, c_BroadCast, SCHM_PrimitiveRegistration, Param.I_ObjectAddress);
                    end
                    else
                    begin
                        SchServer.RobotManager.SendMessage(Param.I_ObjectAddress, c_BroadCast, SCHM_BeginModify, c_NoEventData);
                        Param.Text := Value;
                        Param.IsHidden := True;
                        SchServer.RobotManager.SendMessage(Param.I_ObjectAddress, c_BroadCast, SCHM_EndModify, c_NoEventData);
                    end;
                end;
                Pin := Iter.NextSchObject;
            end;
            Comp.SchIterator_Destroy(Iter);
            if Matched then
                Result := Result + 1
            else if (Kind = 'PINPARAM') then
                Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': no pin ' + PinNum + ' for PINPARAM ' + Name) + '"')
            else if (Sym >= 0) then
                Problems.Add('"' + JSONEscapeString(Comp.LibReference + ': no pin ' + PinNum + ' for ' + Kind) + '"');
        end;
    end;
    SchServer.ProcessControl.PostProcess(Lib, '');
    Lib.GraphicallyInvalidate;
end;

// The value of Key in a '|Key=Value|...|' record, or ''
function PipeRecordValue(Rec: String; Key: String): String;
var
    Start : Integer;
    Rest  : String;
begin
    Result := '';
    Start := Pos('|' + Key + '=', Rec);
    if (Start = 0) then Exit;
    Rest := Copy(Rec, Start + Length(Key) + 2, Length(Rec));
    if (Pos('|', Rest) > 0) then
        Result := Copy(Rest, 1, Pos('|', Rest) - 1)
    else
        Result := Rest;
end;

// A pin's Functions list (Properties panel > Pin > Functions) joined with
// '/', or '' when it has none. ISch_Pin has no property for it; the pin's
// ExportToParameters lists it as PINDEFINEDFUNCTIONSCOUNT and
// PINDEFINEDFUNCTION1..n.
function PinFunctionsText(Pin: ISch_Pin): String;
var
    Exported : String;
    CountText : String;
    Count, i : Integer;
begin
    Result := '';
    Exported := '|' + Pin.ExportToParameters + '|';
    CountText := PipeRecordValue(Exported, 'PINDEFINEDFUNCTIONSCOUNT');
    Count := 0;
    if (CountText <> '') then Count := StrToInt(CountText);
    for i := 1 to Count do
    begin
        if (i > 1) then Result := Result + '/';
        Result := Result + PipeRecordValue(Exported, 'PINDEFINEDFUNCTION' + IntToStr(i));
    end;
end;

// A PINFUNC list as it will be stored: names trimmed, empty ones dropped,
// joined with '/'
function NormalizePinFunctions(List: String): String;
var
    Parts : TStringList;
    i     : Integer;
begin
    Result := '';
    Parts := TStringList.Create;
    try
        Parts.Text := StringReplace(List, '/', #13#10, REPLACEALL);
        for i := 0 to Parts.Count - 1 do
            if (Trim(Parts[i]) <> '') then
            begin
                if (Result <> '') then Result := Result + '/';
                Result := Result + Trim(Parts[i]);
            end;
    finally
        Parts.Free;
    end;
end;

// Replace a pin's Functions list with List ('/'-separated, at least one
// name). There is no setter for it: SetState_FunctionsFromName rebuilds the
// list from the pin's name, so the name is swapped for the list and put back.
// A name with no '/' is ignored by it, so a single function gets a trailing
// '/'. A name with no function in it is ignored too, which is why a script
// cannot clear the list.
procedure SetPinFunctions(Pin: ISch_Pin; List: String);
var
    Saved : String;
begin
    Saved := Pin.Name;
    if (Pos('/', List) = 0) then
        Pin.Name := List + '/'
    else
        Pin.Name := List;
    Pin.SetState_FunctionsFromName;
    Pin.Name := Saved;
end;

// Add a pin's Functions list to its JSON properties, when it has any
procedure AddPinFunctionsJSON(Props: TStringList; Pin: ISch_Pin);
var
    Names : TStringList;
    Items : TStringList;
    i     : Integer;
begin
    Names := TStringList.Create;
    Items := TStringList.Create;
    try
        Names.Text := StringReplace(PinFunctionsText(Pin), '/', #13#10, REPLACEALL);
        for i := 0 to Names.Count - 1 do
            Items.Add('"' + JSONEscapeString(Names[i]) + '"');
        if (Items.Count > 0) then
            Props.Add(BuildJSONArray(Items, 'functions', 2));
    finally
        Names.Free;
        Items.Free;
    end;
end;

// Add a pin's parameters (name, value) to its JSON properties, when it has any
procedure AddPinParametersJSON(Props: TStringList; Pin: ISch_Pin);
var
    Iter   : ISch_Iterator;
    Param  : ISch_Parameter;
    Items  : TStringList;
    PProps : TStringList;
begin
    Items := TStringList.Create;
    try
        Iter := Pin.SchIterator_Create;
        Iter.AddFilter_ObjectSet(MkSet(eParameter));
        Param := Iter.FirstSchObject;
        while (Param <> nil) do
        begin
            if IsOwnParameter(Param, Pin) then
            begin
                PProps := TStringList.Create;
                try
                    AddJSONProperty(PProps, 'name', Param.Name);
                    AddJSONProperty(PProps, 'value', Param.Text);
                    Items.Add(BuildJSONObject(PProps, 3));
                finally
                    PProps.Free;
                end;
            end;
            Param := Iter.NextSchObject;
        end;
        Pin.SchIterator_Destroy(Iter);
        if (Items.Count > 0) then
            Props.Add(BuildJSONArray(Items, 'parameters', 2));
    finally
        Items.Free;
    end;
end;

// Add a symbol's Comment (text, visible), its reference designator and its
// parameters (name, value, visible, location in mils) to its JSON properties
procedure AddSymbolPropertiesJSON(Props: TStringList; Comp: ISch_Component);
var
    Iter   : ISch_Iterator;
    Param  : ISch_Parameter;
    Items  : TStringList;
    PProps : TStringList;
begin
    PProps := TStringList.Create;
    try
        AddJSONProperty(PProps, 'text', Comp.Comment.Text);
        AddJSONBoolean(PProps, 'visible', not Comp.Comment.IsHidden);
        Props.Add('"comment": ' + BuildJSONObject(PProps, 2));
    finally
        PProps.Free;
    end;

    PProps := TStringList.Create;
    try
        AddJSONProperty(PProps, 'text', Comp.Designator.Text);
        AddJSONBoolean(PProps, 'visible', not Comp.Designator.IsHidden);
        AddJSONNumber(PProps, 'x', CoordToMils(Comp.Designator.Location.X));
        AddJSONNumber(PProps, 'y', CoordToMils(Comp.Designator.Location.Y));
        AddJSONProperty(PProps, 'justification', JustificationName(Comp.Designator.Justification));
        AddJSONBoolean(PProps, 'autoposition', Comp.Designator.Autoposition);
        PProps.Add('"font": ' + FontJSON(Comp.Designator.FontID));
        Props.Add('"designator": ' + BuildJSONObject(PProps, 2));
    finally
        PProps.Free;
    end;

    Items := TStringList.Create;
    try
        Iter := Comp.SchIterator_Create;
        Iter.AddFilter_ObjectSet(MkSet(eParameter));
        Param := Iter.FirstSchObject;
        while (Param <> nil) do
        begin
            // The Comment is reported above; pin parameters are reported
            // with their pins
            if (UpperCase(Param.Name) <> 'COMMENT') and IsOwnParameter(Param, Comp) then
            begin
                PProps := TStringList.Create;
                try
                    AddJSONProperty(PProps, 'name', Param.Name);
                    AddJSONProperty(PProps, 'value', Param.Text);
                    AddJSONBoolean(PProps, 'visible', not Param.IsHidden);
                    AddJSONNumber(PProps, 'x', CoordToMils(Param.Location.X));
                    AddJSONNumber(PProps, 'y', CoordToMils(Param.Location.Y));
                    AddJSONProperty(PProps, 'justification', JustificationName(Param.Justification));
                    AddJSONBoolean(PProps, 'autoposition', Param.Autoposition);
                    PProps.Add('"font": ' + FontJSON(Param.FontID));
                    Items.Add(BuildJSONObject(PProps, 2));
                finally
                    PProps.Free;
                end;
            end;
            Param := Iter.NextSchObject;
        end;
        Comp.SchIterator_Destroy(Iter);
        Props.Add(BuildJSONArray(Items, 'parameters', 1));
    finally
        Items.Free;
    end;
end;

// True when the focused document is the schematic library at Path (compared
// with NormalizedPath, so spelling differences do not matter)
function SchLibIsFocused(Path: String): Boolean;
var
    Lib : ISch_Lib;
begin
    Result := False;
    Lib := SchServer.GetCurrentSchDocument;
    if (Lib <> nil) then
        if (Lib.ObjectID = eSchLib) then
            Result := (NormalizedPath(Lib.DocumentName) = NormalizedPath(Path));
end;

// The file path of the focused schematic library, or ''
function LibPathOfFocusedSchLib(Dummy: Integer): String;
var
    Lib : ISch_Lib;
begin
    Result := '';
    Lib := SchServer.GetCurrentSchDocument;
    if (Lib <> nil) then
        if (Lib.ObjectID = eSchLib) then
            Result := Lib.DocumentName;
end;

// TIeeeSymbol names without the leading 'e', in enum order: a name's
// position is its value (eNoSymbol = 0 ... eBidirectionalSignalFlow = 34)
function IeeeSymbolNames(Dummy: Integer): String;
begin
    Result := 'NOSYMBOL|DOT|RIGHTLEFTSIGNALFLOW|CLOCK|ACTIVELOWINPUT|ANALOGSIGNALIN|' +
              'NOTLOGICCONNECTION|SHIFTRIGHT|POSTPONEDOUTPUT|OPENCOLLECTOR|HIZ|HIGHCURRENT|' +
              'PULSE|SCHMITT|DELAY|GROUPLINE|GROUPBIN|ACTIVELOWOUTPUT|PISYMBOL|GREATEREQUAL|' +
              'LESSEQUAL|SIGMA|OPENCOLLECTORPULLUP|OPENEMITTER|OPENEMITTERPULLUP|' +
              'DIGITALSIGNALIN|AND|INVERTOR|OR|XOR|SHIFTLEFT|INPUTOUTPUT|OPENCIRCUITOUTPUT|' +
              'LEFTRIGHTSIGNALFLOW|BIDIRECTIONALSIGNALFLOW';
end;

// The TIeeeSymbol value of a name (case-insensitive, no leading 'e'; 'none'
// is eNoSymbol), or -1 for an unknown name
function IeeeSymbolValue(Name: String): Integer;
var
    i   : Integer;
    Key : String;
begin
    Result := -1;
    Key := UpperCase(Trim(Name));
    if (Key = 'NONE') then
        Key := 'NOSYMBOL';
    if (Key = '') then Exit;
    for i := 0 to 34 do
        if (GetFieldFromPipeString(IeeeSymbolNames(0), i) = Key) then
        begin
            Result := i;
            Exit;
        end;
end;

// The lower-case name of a TIeeeSymbol value; 'none' for eNoSymbol
function IeeeSymbolName(Value: Integer): String;
begin
    if (Value = 0) then
        Result := 'none'
    else
        Result := LowerCase(GetFieldFromPipeString(IeeeSymbolNames(0), Value));
end;

// Text justification names in TTextJustification order: a name's position
// is its value (eJustify_BottomLeft = 0 ... eJustify_TopRight = 8)
function JustificationNames(Dummy: Integer): String;
begin
    Result := 'bottom_left|bottom_center|bottom_right|center_left|center|' +
              'center_right|top_left|top_center|top_right';
end;

// The TTextJustification value of a name (case-insensitive), or -1
function JustificationValue(Name: String): Integer;
var
    i : Integer;
begin
    Result := -1;
    for i := 0 to 8 do
        if (GetFieldFromPipeString(JustificationNames(0), i) = LowerCase(Trim(Name))) then
        begin
            Result := i;
            Exit;
        end;
end;

// The name of a TTextJustification value
function JustificationName(Value: Integer): String;
begin
    Result := GetFieldFromPipeString(JustificationNames(0), Value);
end;

// The font ID for '<font name>:<size>' (e.g. 'Times New Roman:9'), adding
// the font to the font table when it is missing; -1 when the text is not of
// that form. Fonts are always given by name and size: font IDs differ
// between documents.
function FontIDFromSpec(Spec: String): Integer;
var
    i, Cut   : Integer;
    FontName : String;
    SizeText : String;
begin
    Result := -1;
    Cut := 0;
    for i := 1 to Length(Spec) do
        if (Copy(Spec, i, 1) = ':') then
            Cut := i;
    if (Cut < 2) then Exit;
    FontName := Trim(Copy(Spec, 1, Cut - 1));
    SizeText := Trim(Copy(Spec, Cut + 1, Length(Spec)));
    if (FontName = '') or (SizeText = '') or (Length(SizeText) > 3) then Exit;
    for i := 1 to Length(SizeText) do
        if (Pos(Copy(SizeText, i, 1), '0123456789') = 0) then Exit;
    if (StrToInt(SizeText) < 1) then Exit;
    Result := SchServer.FontManager.GetFontID(StrToInt(SizeText), 0, False, False, False, False, FontName);
end;

// A font as JSON: {"name": ..., "size": ...}
function FontJSON(FontID: Integer): String;
var
    Props : TStringList;
begin
    Props := TStringList.Create;
    try
        AddJSONProperty(Props, 'name', SchServer.FontManager.FontName[FontID]);
        AddJSONInteger(Props, 'size', SchServer.FontManager.Size[FontID]);
        Result := BuildJSONObject(Props, 3);
    finally
        Props.Free;
    end;
end;


// ---------------------------------------------------------------------------
// edit_schematic: change an existing sheet. Every edit is reported to
// Altium's undo system - one PreProcess/PostProcess around the whole edit,
// SCHM_BeginModify/EndModify around each change to an existing object,
// SCHM_PrimitiveRegistration for each object added or removed - so a single
// Undo in Altium takes the whole edit back and the user's own edits stay
// undoable.

// The component with this designator (and part, when Part > 0); nil when
// there is none. Ambiguous is set when several parts share the designator
// and no part was given.
function FindSchComponent(Doc: ISch_Document; Designator: String; Part: Integer; var Ambiguous: Boolean): ISch_Component;
var
    Iterator : ISch_Iterator;
    Comp     : ISch_Component;
begin
    Result := nil;
    Ambiguous := False;
    Iterator := Doc.SchIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eSchComponent));
    Comp := Iterator.FirstSchObject;
    while Comp <> nil do
    begin
        if (UpperCase(Comp.Designator.Text) = UpperCase(Designator)) and
           ((Part <= 0) or (Comp.CurrentPartID = Part)) then
        begin
            if Result <> nil then Ambiguous := True;
            Result := Comp;
        end;
        Comp := Iterator.NextSchObject;
    end;
    Doc.SchIterator_Destroy(Iterator);
end;

// The designator, comment or named parameter of Comp; nil when absent
function FindSchText(Comp: ISch_Component; Name: String): ISch_GraphicalObject;
var
    Iterator : ISch_Iterator;
    Param    : ISch_Parameter;
begin
    Result := nil;
    if UpperCase(Name) = 'DESIGNATOR' then
    begin
        Result := Comp.Designator;
        Exit;
    end;
    if UpperCase(Name) = 'COMMENT' then
    begin
        Result := Comp.Comment;
        Exit;
    end;
    Iterator := Comp.SchIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eParameter));
    Param := Iterator.FirstSchObject;
    while (Param <> nil) and (Result = nil) do
    begin
        if UpperCase(Param.Name) = UpperCase(Name) then Result := Param;
        Param := Iterator.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iterator);
end;

procedure SchBeginModify(Obj: ISch_GraphicalObject);
begin
    SchServer.RobotManager.SendMessage(Obj.I_ObjectAddress, c_BroadCast, SCHM_BeginModify, c_NoEventData);
end;

procedure SchEndModify(Obj: ISch_GraphicalObject);
begin
    SchServer.RobotManager.SendMessage(Obj.I_ObjectAddress, c_BroadCast, SCHM_EndModify, c_NoEventData);
end;

procedure SchRegister(Doc: ISch_Document; Obj: ISch_GraphicalObject);
begin
    Doc.RegisterSchObjectInContainer(Obj);
    SchServer.RobotManager.SendMessage(Doc.I_ObjectAddress, c_BroadCast, SCHM_PrimitiveRegistration, Obj.I_ObjectAddress);
end;

procedure SchRemove(Doc: ISch_Document; Obj: ISch_GraphicalObject);
begin
    Doc.RemoveSchObject(Obj);
    SchServer.RobotManager.SendMessage(Doc.I_ObjectAddress, c_BroadCast, SCHM_PrimitiveRegistration, Obj.I_ObjectAddress);
end;

// Does the wire pass through or end at (X, Y), within Tol (internal units)?
function WireTouches(Wire: ISch_Wire; X: Integer; Y: Integer; Tol: Integer): Boolean;
var
    k, X1, Y1, X2, Y2 : Integer;
begin
    Result := False;
    for k := 1 to Wire.VerticesCount - 1 do
    begin
        X1 := Wire.Vertex[k].X; Y1 := Wire.Vertex[k].Y;
        X2 := Wire.Vertex[k + 1].X; Y2 := Wire.Vertex[k + 1].Y;
        if (X >= Min(X1, X2) - Tol) and (X <= Max(X1, X2) + Tol) and
           (Y >= Min(Y1, Y2) - Tol) and (Y <= Max(Y1, Y2) + Tol) then
            // axis-aligned and diagonal segments alike: distance to the line
            if Abs((X - X1) * (Y2 - Y1) - (Y - Y1) * (X2 - X1)) <=
               Tol * Sqrt(Sqr(X2 - X1) + Sqr(Y2 - Y1)) + Tol then
                Result := True;
    end;
end;

// Remove the objects of Kind at (X, Y): a wire passing through the point,
// or a label, port, junction or no-ERC whose location is the point. Text,
// when given, must match too. Returns how many were removed.
function DeleteSchObjectsAt(Doc: ISch_Document; Kind: String; X: Integer; Y: Integer; Text: String): Integer;
var
    Iterator : ISch_Iterator;
    Obj      : ISch_GraphicalObject;
    Hits     : TList;
    i, Tol   : Integer;
    Match    : Boolean;
begin
    Result := 0;
    Tol := MilsToCoord(1);
    Hits := TList.Create;
    try
        Iterator := Doc.SchIterator_Create;
        if Kind = 'wire' then Iterator.AddFilter_ObjectSet(MkSet(eWire))
        else if Kind = 'net_label' then Iterator.AddFilter_ObjectSet(MkSet(eNetLabel))
        else if Kind = 'power_port' then Iterator.AddFilter_ObjectSet(MkSet(ePowerObject))
        else if Kind = 'junction' then Iterator.AddFilter_ObjectSet(MkSet(eJunction))
        else if Kind = 'no_erc' then Iterator.AddFilter_ObjectSet(MkSet(eNoERC))
        else if Kind = 'port' then Iterator.AddFilter_ObjectSet(MkSet(ePort))
        else Iterator.AddFilter_ObjectSet(MkSet(eLabel));
        Obj := Iterator.FirstSchObject;
        while Obj <> nil do
        begin
            if Kind = 'wire' then
                Match := WireTouches(Obj, X, Y, Tol)
            else
                Match := (Abs(Obj.Location.X - X) <= Tol) and (Abs(Obj.Location.Y - Y) <= Tol);
            if Match and (Text <> '') then
            begin
                if Kind = 'port' then Match := UpperCase(Obj.Name) = UpperCase(Text)
                else if Kind <> 'wire' then Match := UpperCase(Obj.Text) = UpperCase(Text);
            end;
            if Match then Hits.Add(Obj);
            Obj := Iterator.NextSchObject;
        end;
        Doc.SchIterator_Destroy(Iterator);
        // Removed after the walk, not during it
        for i := 0 to Hits.Count - 1 do
        begin
            SchRemove(Doc, Hits[i]);
            Result := Result + 1;
        end;
    finally
        Hits.Free;
    end;
end;

// Sets the text Name of Comp (a parameter, or the Designator or Comment) to
// Value. A missing parameter is added and registered, so undo and the
// netlist see it. Visible: 1 shown, 0 hidden, -1 unchanged (a new
// parameter is then hidden).
procedure SetSchParameter(Comp: ISch_Component; Name, Value: String; Visible: Integer);
var
    Obj   : ISch_GraphicalObject;
    Param : ISch_Parameter;
begin
    Obj := FindSchText(Comp, Name);
    if Obj = nil then
    begin
        Param := SchServer.SchObjectFactory(eParameter, eCreate_Default);
        Param.Name := Name;
        Param.Text := Value;
        Param.IsHidden := Visible <> 1;
        Param.Location := Comp.Location;
        Comp.AddSchObject(Param);
        SchServer.RobotManager.SendMessage(Comp.I_ObjectAddress, c_BroadCast, SCHM_PrimitiveRegistration, Param.I_ObjectAddress);
    end
    else
    begin
        SchBeginModify(Obj);
        Obj.Text := Value;
        if Visible >= 0 then Obj.IsHidden := Visible = 0;
        SchEndModify(Obj);
    end;
end;

// Links a placed component to its DbLib row as Altium's own placement from a
// DbLib does: Rec continues at field First with
// DB|library|table|key|description|n|name|visible|value...|m|footprint...
// The footprints replace the symbol's own, the first one current.
procedure ApplyDbLink(Comp: ISch_Component; Rec: String; First: Integer);
var
    Iter : ISch_Iterator;
    Impl : ISch_Implementation;
    Old  : TInterfaceList;
    F, N, i, Vis : Integer;
begin
    Comp.SourceLibraryName := GetFieldFromPipeString(Rec, First + 1);
    Comp.LibraryPath := '*';
    Comp.DatabaseTableName := GetFieldFromPipeString(Rec, First + 2);
    Comp.DesignItemId := GetFieldFromPipeString(Rec, First + 3);
    // Without a Comment column the symbol keeps its own comment. A symbol with
    // none shows its name, as on parts Altium placed from a DbLib; one left at
    // the library editor's '*' shows the key
    if GetFieldFromPipeString(Rec, 8) = '' then
    begin
        if Comp.Comment.Text = '' then Comp.Comment.Text := Comp.LibReference
        else if Comp.Comment.Text = '*' then Comp.Comment.Text := GetFieldFromPipeString(Rec, First + 3);
    end;
    if GetFieldFromPipeString(Rec, First + 4) <> '' then
        Comp.ComponentDescription := GetFieldFromPipeString(Rec, First + 4);
    F := First + 5;
    N := StrToInt(GetFieldFromPipeString(Rec, F));
    for i := 0 to N - 1 do
    begin
        // Visible On Add: a parameter the symbol already has keeps its own
        // visibility unless the map asks for it to be shown
        Vis := StrToInt(GetFieldFromPipeString(Rec, F + 2 + 3 * i));
        if (Vis = 0) and (FindSchText(Comp, GetFieldFromPipeString(Rec, F + 1 + 3 * i)) <> nil) then Vis := -1;
        SetSchParameter(Comp, GetFieldFromPipeString(Rec, F + 1 + 3 * i),
                        GetFieldFromPipeString(Rec, F + 3 + 3 * i), Vis);
    end;
    F := F + 1 + 3 * N;
    N := StrToIntDef(GetFieldFromPipeString(Rec, F), 0);
    if N = 0 then Exit;
    Old := TInterfaceList.Create;
    try
        Iter := Comp.SchIterator_Create;
        Iter.AddFilter_ObjectSet(MkSet(eImplementation));
        Impl := Iter.FirstSchObject;
        while Impl <> nil do
        begin
            if SameText(Impl.ModelType, 'PCBLIB') then Old.Add(Impl);
            Impl := Iter.NextSchObject;
        end;
        Comp.SchIterator_Destroy(Iter);
        for i := 0 to Old.Count - 1 do
            Comp.RemoveSchImplementation(Old.Items[i]);
    finally
        Old.Free;
    end;
    for i := 1 to N do
    begin
        Impl := Comp.AddSchImplementation;
        Impl.ModelName := GetFieldFromPipeString(Rec, F + i);
        Impl.ModelType := 'PCBLIB';
        Impl.ClearAllDatafileLinks;
        Impl.AddDataFileLink(GetFieldFromPipeString(Rec, F + i), '', 'PCBLib');
        Impl.UseComponentLibrary := True;
        Impl.DatabaseDatalinksLocked := True;
        Impl.IsCurrent := i = 1;
    end;
end;

// Place a symbol from a .SchLib on Doc. Opening the library makes it the
// current document, so Doc is held by reference throughout.
// A copy of the symbol named Symbol of the symbol library file LibPath, not
// yet on any sheet; nil with Msg set when there is none. The library is read
// from its document (opened if need be), so a symbol added or changed since
// Altium last loaded the file is seen.
function LoadLibSymbol(LibPath: String; Symbol: String; var Msg: String): ISch_Component;
var
    LibDoc   : ISch_Document;
    Iterator : ISch_Iterator;
    Prim     : ISch_GraphicalObject;
    Found    : ISch_Component;
begin
    Result := nil;
    if not FileExists(LibPath) then
    begin
        Msg := 'library not found: ' + LibPath;
        Exit;
    end;
    OpenLibraryDocument('SchLib', LibPath);
    LibDoc := SchServer.GetSchDocumentByPath(LibPath);
    if (LibDoc = nil) or (LibDoc.ObjectID <> eSchLib) then
    begin
        Msg := 'could not open the symbol library ' + LibPath;
        Exit;
    end;
    Found := nil;
    Iterator := LibDoc.SchLibIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eSchComponent));
    Prim := Iterator.FirstSchObject;
    while Prim <> nil do
    begin
        if Prim.LibReference = Symbol then Found := Prim;
        Prim := Iterator.NextSchObject;
    end;
    LibDoc.SchIterator_Destroy(Iterator);
    if Found = nil then
    begin
        Msg := Symbol + ' not found in ' + LibPath;
        Exit;
    end;
    Result := ReplicateLibSymbol(Found);
    Result.LibraryPath := LibPath;
    Result.SourceLibraryName := ExtractFileName(LibPath);
end;

function PlaceSchComponent(Doc: ISch_Document; Rec: String; var Msg: String): Boolean;
var
    Replica : ISch_Component;
begin
    Result := False;
    Replica := LoadLibSymbol(GetFieldFromPipeString(Rec, 2), GetFieldFromPipeString(Rec, 3), Msg);
    if Replica = nil then Exit;
    Replica.Designator.Text := GetFieldFromPipeString(Rec, 1);
    Replica.Orientation := StrToInt(GetFieldFromPipeString(Rec, 6));
    SchRegister(Doc, Replica);
    if GetFieldFromPipeString(Rec, 7) = '1' then
        Replica.Mirror(Replica.Location);
    Replica.MoveByXY(StrToInt(GetFieldFromPipeString(Rec, 4)) - Replica.Location.X,
                     StrToInt(GetFieldFromPipeString(Rec, 5)) - Replica.Location.Y);
    if GetFieldFromPipeString(Rec, 8) <> '' then Replica.Comment.Text := GetFieldFromPipeString(Rec, 8);
    if GetFieldFromPipeString(Rec, 9) = 'DB' then ApplyDbLink(Replica, Rec, 9);
    Result := True;
end;

// The sheet symbol whose sheet name (or, failing that, file name) is Name;
// nil with Msg set when there is none or several
function FindSheetSymbol(Doc: ISch_Document; Name: String; var Msg: String): ISch_SheetSymbol;
var
    Iterator : ISch_Iterator;
    Sym      : ISch_SheetSymbol;
    ByName, ByFile : TInterfaceList;
begin
    Result := nil;
    ByName := TInterfaceList.Create;
    ByFile := TInterfaceList.Create;
    try
        Iterator := Doc.SchIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eSheetSymbol));
        Sym := Iterator.FirstSchObject;
        while Sym <> nil do
        begin
            if SameText(Sym.SheetName.Text, Name) then ByName.Add(Sym);
            if SameText(Sym.SheetFileName.Text, Name) then ByFile.Add(Sym);
            Sym := Iterator.NextSchObject;
        end;
        Doc.SchIterator_Destroy(Iterator);
        if ByName.Count = 1 then Result := ByName.Items[0]
        else if (ByName.Count = 0) and (ByFile.Count = 1) then Result := ByFile.Items[0]
        else if ByName.Count + ByFile.Count = 0 then Msg := 'no sheet symbol named ' + Name
        else Msg := IntToStr(ByName.Count + ByFile.Count) + ' sheet symbols match ' + Name + '; give its sheet name';
    finally
        ByName.Free;
        ByFile.Free;
    end;
end;

function FindSheetEntry(Sym: ISch_SheetSymbol; Name: String): ISch_SheetEntry;
var
    Iterator : ISch_Iterator;
    Entry    : ISch_SheetEntry;
begin
    Result := nil;
    Iterator := Sym.SchIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eSheetEntry));
    Entry := Iterator.FirstSchObject;
    while Entry <> nil do
    begin
        if SameText(Entry.Name, Name) then Result := Entry;
        Entry := Iterator.NextSchObject;
    end;
    Sym.SchIterator_Destroy(Iterator);
end;

// An integer field of Rec, or Keep when it is empty
function SchField(Rec: String; i: Integer; Keep: Integer): Integer;
begin
    Result := StrToIntDef(GetFieldFromPipeString(Rec, i), Keep);
end;

// Whether an entry on Side (0 left, 1 right, 2 top, 3 bottom) at Distance
// along it (from the top edge, or from the left edge on the top and bottom
// sides) lies within a symbol Width wide and Height high
function EntryFits(Side, Distance, Width, Height: Integer): Boolean;
begin
    if (Side = 2) or (Side = 3) then
        Result := (Distance >= 0) and (Distance < Width)
    else
        Result := (Distance >= 0) and (Distance < Height);
end;

// The name of the first entry of Sym that a symbol Width x Height would
// leave outside it; '' when every entry fits
function EntryOutside(Sym: ISch_SheetSymbol; Width, Height: Integer): String;
var
    Iterator : ISch_Iterator;
    Entry    : ISch_SheetEntry;
begin
    Result := '';
    Iterator := Sym.SchIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eSheetEntry));
    Entry := Iterator.FirstSchObject;
    while Entry <> nil do
    begin
        if Result = '' then
            if not EntryFits(Entry.Side, Entry.DistanceFromTop, Width, Height) then
                Result := Entry.Name;
        Entry := Iterator.NextSchObject;
    end;
    Sym.SchIterator_Destroy(Iterator);
end;

// Puts Entry where its side and distance place it on Sym. Altium recomputes
// an entry's location from them only when the sheet loads; until then it
// stays drawn where it was. The symbol's location is its top left corner;
// the distance runs down from the top on the left and right sides, right
// from the left edge on the top and bottom.
procedure PlaceSheetEntry(Sym: ISch_SheetSymbol; Entry: ISch_SheetEntry);
begin
    if Entry.Side = 0 then Entry.Location := Point(Sym.Location.X, Sym.Location.Y - Entry.DistanceFromTop)
    else if Entry.Side = 1 then Entry.Location := Point(Sym.Location.X + Sym.XSize, Sym.Location.Y - Entry.DistanceFromTop)
    else if Entry.Side = 2 then Entry.Location := Point(Sym.Location.X + Entry.DistanceFromTop, Sym.Location.Y)
    else Entry.Location := Point(Sym.Location.X + Entry.DistanceFromTop, Sym.Location.Y - Sym.YSize);
end;

// Places every entry of Sym where its side and distance put it, after a
// resize moved the right or bottom edge
procedure PlaceSheetEntries(Sym: ISch_SheetSymbol);
var
    Iterator : ISch_Iterator;
    Entry    : ISch_SheetEntry;
    Entries  : TInterfaceList;
    i        : Integer;
begin
    Entries := TInterfaceList.Create;
    try
        Iterator := Sym.SchIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eSheetEntry));
        Entry := Iterator.FirstSchObject;
        while Entry <> nil do
        begin
            Entries.Add(Entry);
            Entry := Iterator.NextSchObject;
        end;
        Sym.SchIterator_Destroy(Iterator);
        for i := 0 to Entries.Count - 1 do
        begin
            Entry := Entries.Items[i];
            SchBeginModify(Entry);
            PlaceSheetEntry(Sym, Entry);
            SchEndModify(Entry);
        end;
    finally
        Entries.Free;
    end;
end;

// SHEETSYM|sheet|x|y|width|height|fill|border|line_width|name_x|name_y|file_x|file_y
// (x, y: top left; '' keeps a value). A size that would leave an entry
// outside the symbol is refused; on a resize the entries on the right and
// bottom sides move with their edge (wires to them are not dragged).
function EditSheetSymbol(Doc: ISch_Document; Rec: String; var Msg: String): Boolean;
var
    Sym : ISch_SheetSymbol;
    X, Y, W, H : Integer;
    Outside : String;
    Resized : Boolean;
begin
    Result := False;
    Sym := FindSheetSymbol(Doc, GetFieldFromPipeString(Rec, 1), Msg);
    if Sym = nil then Exit;
    W := SchField(Rec, 4, Sym.XSize);
    H := SchField(Rec, 5, Sym.YSize);
    Resized := (W <> Sym.XSize) or (H <> Sym.YSize);
    if Resized then
    begin
        Outside := EntryOutside(Sym, W, H);
        if Outside <> '' then
        begin
            Msg := 'entry ' + Outside + ' would be outside the resized symbol; move it first (edit_sheet_entry distance)';
            Exit;
        end;
    end;
    SchBeginModify(Sym);
    // MoveByXY carries the entries and the name and file texts along
    X := SchField(Rec, 2, Sym.Location.X);
    Y := SchField(Rec, 3, Sym.Location.Y);
    if (X <> Sym.Location.X) or (Y <> Sym.Location.Y) then Sym.MoveByXY(X - Sym.Location.X, Y - Sym.Location.Y);
    Sym.XSize := W;
    Sym.YSize := H;
    Sym.AreaColor := SchField(Rec, 6, Sym.AreaColor);
    Sym.Color := SchField(Rec, 7, Sym.Color);
    Sym.LineWidth := SchField(Rec, 8, Sym.LineWidth);
    SchEndModify(Sym);
    if Resized then PlaceSheetEntries(Sym);
    if GetFieldFromPipeString(Rec, 9) <> '' then
    begin
        SchBeginModify(Sym.SheetName);
        Sym.SheetName.Autoposition := False;
        Sym.SheetName.MoveToXY(SchField(Rec, 9, 0), SchField(Rec, 10, 0));
        SchEndModify(Sym.SheetName);
    end;
    if GetFieldFromPipeString(Rec, 11) <> '' then
    begin
        SchBeginModify(Sym.SheetFileName);
        Sym.SheetFileName.Autoposition := False;
        Sym.SheetFileName.MoveToXY(SchField(Rec, 11, 0), SchField(Rec, 12, 0));
        SchEndModify(Sym.SheetFileName);
    end;
    Result := True;
end;

// SHEETENTRY|sheet|entry|side|distance|io type|style|new name: distance is
// from the top edge on the left and right sides, from the left edge on the
// top and bottom; a place outside the symbol is refused
function EditSheetEntry(Doc: ISch_Document; Rec: String; var Msg: String): Boolean;
var
    Sym   : ISch_SheetSymbol;
    Entry : ISch_SheetEntry;
    NewSide, NewDistance : Integer;
begin
    Result := False;
    Sym := FindSheetSymbol(Doc, GetFieldFromPipeString(Rec, 1), Msg);
    if Sym = nil then Exit;
    Entry := FindSheetEntry(Sym, GetFieldFromPipeString(Rec, 2));
    if Entry = nil then
    begin
        Msg := 'sheet symbol ' + GetFieldFromPipeString(Rec, 1) + ' has no entry ' + GetFieldFromPipeString(Rec, 2);
        Exit;
    end;
    NewSide := SchField(Rec, 3, Entry.Side);
    NewDistance := SchField(Rec, 4, Entry.DistanceFromTop);
    if not EntryFits(NewSide, NewDistance, Sym.XSize, Sym.YSize) then
    begin
        Msg := 'that distance puts entry ' + Entry.Name + ' outside the sheet symbol';
        Exit;
    end;
    SchBeginModify(Entry);
    Entry.Side := NewSide;
    Entry.DistanceFromTop := NewDistance;
    Entry.IOType := SchField(Rec, 5, Entry.IOType);
    Entry.Style := SchField(Rec, 6, Entry.Style);
    if GetFieldFromPipeString(Rec, 7) <> '' then Entry.Name := GetFieldFromPipeString(Rec, 7);
    PlaceSheetEntry(Sym, Entry);
    SchEndModify(Entry);
    Result := True;
end;

// Whether (X, Y) lies on the segment A-B within Tol, away from its ends
function InsideSegment(AX, AY, BX, BY, X, Y, Tol: Integer): Boolean;
var
    Lo, Hi : Integer;
    Len, Cross : Double;
begin
    Result := False;
    if (Abs(AX - X) <= Tol) and (Abs(AY - Y) <= Tol) then Exit;
    if (Abs(BX - X) <= Tol) and (Abs(BY - Y) <= Tol) then Exit;
    if AX < BX then begin Lo := AX; Hi := BX; end else begin Lo := BX; Hi := AX; end;
    if (X < Lo - Tol) or (X > Hi + Tol) then Exit;
    if AY < BY then begin Lo := AY; Hi := BY; end else begin Lo := BY; Hi := AY; end;
    if (Y < Lo - Tol) or (Y > Hi + Tol) then Exit;
    Len := Sqrt(Sqr(1.0 * (BX - AX)) + Sqr(1.0 * (BY - AY)));
    if Len = 0 then Exit;
    Cross := (1.0 * (BX - AX)) * (Y - AY) - (1.0 * (BY - AY)) * (X - AX);
    Result := Abs(Cross) / Len <= Tol;
end;

// Whether an end of Port (its location, or the other end Width along it)
// is within Tol of (X, Y)
function PortEndAt(Port: ISch_Port; X, Y, Tol: Integer): Boolean;
var
    EX, EY : Integer;
begin
    Result := (Abs(Port.Location.X - X) <= Tol) and (Abs(Port.Location.Y - Y) <= Tol);
    EX := Port.Location.X;
    EY := Port.Location.Y;
    // Styles 4 and up (none_vertical, top, bottom, top_bottom) run upwards
    if Port.Style >= 4 then EY := EY + Port.Width else EX := EX + Port.Width;
    if (Abs(EX - X) <= Tol) and (Abs(EY - Y) <= Tol) then Result := True;
end;

// WIREVTX|x|y|to_x|to_y: moves the vertex at x, y of every wire with one
// there, so wires that meet at it stay joined. Junctions, net labels and
// power ports located there, and ports with an end there, move along by
// the same offset, so they stay connected. Refused when a wire passes
// through the point between its vertices: moving the vertex would break
// that T connection.
function MoveWireVertex(Doc: ISch_Document; Rec: String; var Msg: String): Boolean;
var
    Iterator : ISch_Iterator;
    Wire     : ISch_Wire;
    Obj      : ISch_GraphicalObject;
    Hits, VertexNos : TList;
    Riders   : TInterfaceList;
    X, Y, TX, TY, Tol, k, i, n : Integer;
    Through, Slanted : Boolean;
    P        : TLocation;
    Note     : TStringList;
begin
    Result := False;
    X := SchField(Rec, 1, 0);
    Y := SchField(Rec, 2, 0);
    TX := SchField(Rec, 3, 0);
    TY := SchField(Rec, 4, 0);
    Tol := MilsToCoord(1);
    Through := False;
    Hits := TList.Create;
    VertexNos := TList.Create;
    Riders := TInterfaceList.Create;
    try
        Iterator := Doc.SchIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eWire));
        Wire := Iterator.FirstSchObject;
        while Wire <> nil do
        begin
            for k := 1 to Wire.VerticesCount do
            begin
                if (Abs(Wire.Vertex[k].X - X) <= Tol) and (Abs(Wire.Vertex[k].Y - Y) <= Tol) then
                begin
                    Hits.Add(Wire);
                    VertexNos.Add(k);
                end;
                if k < Wire.VerticesCount then
                    if InsideSegment(Wire.Vertex[k].X, Wire.Vertex[k].Y, Wire.Vertex[k + 1].X,
                                     Wire.Vertex[k + 1].Y, X, Y, Tol) then
                        Through := True;
            end;
            Wire := Iterator.NextSchObject;
        end;
        Doc.SchIterator_Destroy(Iterator);
        if Hits.Count = 0 then
        begin
            Msg := 'no wire has a vertex at that point';
            Exit;
        end;
        if Through then
        begin
            Msg := 'a wire passes through that point between its vertices; moving the vertex would disconnect it';
            Exit;
        end;
        Iterator := Doc.SchIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eJunction, eNetLabel, ePowerObject, ePort));
        Obj := Iterator.FirstSchObject;
        while Obj <> nil do
        begin
            if Obj.ObjectId = ePort then
            begin
                if PortEndAt(Obj, X, Y, Tol) then Riders.Add(Obj);
            end
            else if (Abs(Obj.Location.X - X) <= Tol) and (Abs(Obj.Location.Y - Y) <= Tol) then
                Riders.Add(Obj);
            Obj := Iterator.NextSchObject;
        end;
        Doc.SchIterator_Destroy(Iterator);
        Slanted := False;
        for i := 0 to Hits.Count - 1 do
        begin
            Wire := Hits[i];
            SchBeginModify(Wire);
            P := Wire.Vertex[VertexNos[i]];
            P.X := TX;
            P.Y := TY;
            Wire.Vertex[VertexNos[i]] := P;
            SchEndModify(Wire);
            // A neighbouring vertex neither level with nor above the new
            // place: that segment now runs at a slant
            k := VertexNos[i];
            for n := k - 1 to k + 1 do
                if (n <> k) and (n >= 1) and (n <= Wire.VerticesCount) then
                    if (Abs(Wire.Vertex[n].X - TX) > Tol) and (Abs(Wire.Vertex[n].Y - TY) > Tol) then
                        Slanted := True;
        end;
        if Slanted and (SchEditDetails <> nil) then
        begin
            Note := TStringList.Create;
            try
                AddJSONProperty(Note, 'op', 'move_wire_vertex');
                AddJSONInteger(Note, 'x', X);
                AddJSONInteger(Note, 'y', Y);
                AddJSONInteger(Note, 'to_x', TX);
                AddJSONInteger(Note, 'to_y', TY);
                AddJSONBoolean(Note, 'slanted', True);
                SchEditDetails.Add(BuildJSONObject(Note, 1));
            finally
                Note.Free;
            end;
        end;
        // By the offset, not to the point: a port may meet the vertex with
        // its far end
        for i := 0 to Riders.Count - 1 do
        begin
            Obj := Riders.Items[i];
            SchBeginModify(Obj);
            Obj.MoveByXY(TX - X, TY - Y);
            SchEndModify(Obj);
        end;
        Result := True;
    finally
        Hits.Free;
        VertexNos.Free;
        Riders.Free;
    end;
end;

// The wire end nearest (X, Y) within Radius, in WX, WY; False when none
function NearestWireEnd(Doc: ISch_Document; X, Y, Radius: Integer; var WX: Integer; var WY: Integer): Boolean;
var
    Iterator : ISch_Iterator;
    Wire     : ISch_Wire;
    k        : Integer;
    D, Best  : Double;
begin
    Result := False;
    Best := Radius;
    Iterator := Doc.SchIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eWire));
    Wire := Iterator.FirstSchObject;
    while Wire <> nil do
    begin
        for k := 1 to Wire.VerticesCount do
            if (k = 1) or (k = Wire.VerticesCount) then
            begin
                D := Sqrt(Sqr(1.0 * (Wire.Vertex[k].X - X)) + Sqr(1.0 * (Wire.Vertex[k].Y - Y)));
                if D <= Best then
                begin
                    Best := D;
                    WX := Wire.Vertex[k].X;
                    WY := Wire.Vertex[k].Y;
                    Result := True;
                end;
            end;
        Wire := Iterator.NextSchObject;
    end;
    Doc.SchIterator_Destroy(Iterator);
end;

// LABELMOVE|x|y|text|to_x|to_y|orientation|justification|snap radius
// Moves the net label at x, y (with that text, when given) to to_x, to_y
// (or keeps its place), then onto the nearest wire end within the radius
// when one is given
function MoveNetLabel(Doc: ISch_Document; Rec: String; var Msg: String): Boolean;
var
    Iterator : ISch_Iterator;
    Lbl, Found : ISch_NetLabel;
    X, Y, Tol, TX, TY, WX, WY, Radius, n : Integer;
begin
    Result := False;
    X := SchField(Rec, 1, 0);
    Y := SchField(Rec, 2, 0);
    Tol := MilsToCoord(1);
    Found := nil;
    n := 0;
    Iterator := Doc.SchIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eNetLabel));
    Lbl := Iterator.FirstSchObject;
    while Lbl <> nil do
    begin
        if (Abs(Lbl.Location.X - X) <= Tol) and (Abs(Lbl.Location.Y - Y) <= Tol) and
           ((GetFieldFromPipeString(Rec, 3) = '') or SameText(Lbl.Text, GetFieldFromPipeString(Rec, 3))) then
        begin
            Found := Lbl;
            n := n + 1;
        end;
        Lbl := Iterator.NextSchObject;
    end;
    Doc.SchIterator_Destroy(Iterator);
    if Found = nil then
    begin
        Msg := 'no net label at that point';
        Exit;
    end;
    if n > 1 then
    begin
        Msg := IntToStr(n) + ' net labels at that point; give text';
        Exit;
    end;
    TX := SchField(Rec, 4, Found.Location.X);
    TY := SchField(Rec, 5, Found.Location.Y);
    Radius := SchField(Rec, 8, 0);
    if Radius > 0 then
    begin
        if not NearestWireEnd(Doc, TX, TY, Radius, WX, WY) then
        begin
            Msg := 'no wire end within ' + IntToStr(Round(CoordToMils(Radius))) + ' mil of the label''s target';
            Exit;
        end;
        TX := WX;
        TY := WY;
    end;
    SchBeginModify(Found);
    Found.MoveToXY(TX, TY);
    Found.Orientation := SchField(Rec, 6, Found.Orientation);
    Found.Justification := SchField(Rec, 7, Found.Justification);
    SchEndModify(Found);
    Result := True;
end;

// One edit record; Msg says why it failed
// The pins of a single-part Comp in the display mode it shows, as
// 'pin=x|y|orientation|name' in List: x, y is the connection point (hot end)
// in internal units, orientation the pin's direction on the sheet. False when
// a pin number appears twice, so pins cannot be matched by number. No part
// filter: a part loaded from a library and not yet placed may not say which
// part it shows.
function CollectPinHots(Comp: ISch_Component; List: TStringList): Boolean;
var
    Iter : ISch_Iterator;
    Pin  : ISch_Pin;
    HotX, HotY : Integer;
begin
    Result := True;
    List.Clear;
    Iter := Comp.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(ePin));
    Pin := Iter.FirstSchObject;
    while Pin <> nil do
    begin
        if Pin.OwnerPartDisplayMode = Comp.DisplayMode then
        begin
            if List.IndexOfName(Pin.Designator) >= 0 then Result := False;
            GetPinHotEnd(Pin, HotX, HotY);
            List.Add(Pin.Designator + '=' + IntToStr(HotX) + '|' + IntToStr(HotY) + '|' +
                     IntToStr(Pin.Orientation) + '|' + Pin.Name);
        end;
        Pin := Iter.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iter);
end;

// Whether Comp has pins on a part other than the first: a multi-part part
function HasSeveralParts(Comp: ISch_Component): Boolean;
var
    Iter : ISch_Iterator;
    Pin  : ISch_Pin;
begin
    Result := False;
    Iter := Comp.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(ePin));
    Pin := Iter.FirstSchObject;
    while Pin <> nil do
    begin
        if Pin.OwnerPartId > 1 then Result := True;
        Pin := Iter.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iter);
end;

// The model name of Comp's current footprint ('' when it has none)
function CurrentFootprint(Comp: ISch_Component): String;
var
    Iter : ISch_Iterator;
    Impl : ISch_Implementation;
begin
    Result := '';
    Iter := Comp.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(eImplementation));
    Impl := Iter.FirstSchObject;
    while Impl <> nil do
    begin
        if SameText(Impl.ModelType, 'PCBLIB') and ((Result = '') or Impl.IsCurrent) then
            Result := Impl.ModelName;
        Impl := Iter.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iter);
end;

// The model names of all of Comp's footprints, comma separated
function FootprintNames(Comp: ISch_Component): String;
var
    Iter : ISch_Iterator;
    Impl : ISch_Implementation;
begin
    Result := '';
    Iter := Comp.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(eImplementation));
    Impl := Iter.FirstSchObject;
    while Impl <> nil do
    begin
        if SameText(Impl.ModelType, 'PCBLIB') then
        begin
            if Result <> '' then Result := Result + ',';
            Result := Result + Impl.ModelName;
        end;
        Impl := Iter.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iter);
end;

// Adds Obj to Items as {name, text, left, bottom, right, top} when it is shown
procedure AddVisibleText(Items: TStringList; Obj: ISch_GraphicalObject; Name: String);
var
    Item : TStringList;
    Rect : IDispatch;
begin
    if Obj = nil then Exit;
    if Obj.IsHidden then Exit;
    Rect := Obj.BoundingRectangle;
    Item := TStringList.Create;
    try
        AddJSONProperty(Item, 'name', Name);
        AddJSONProperty(Item, 'text', Obj.Text);
        AddJSONInteger(Item, 'left', Rect.Left);
        AddJSONInteger(Item, 'bottom', Rect.Bottom);
        AddJSONInteger(Item, 'right', Rect.Right);
        AddJSONInteger(Item, 'top', Rect.Top);
        Items.Add(BuildJSONObject(Item, 2));
    finally
        Item.Free;
    end;
end;

// The designator, comment and parameters of Comp that are shown
procedure AddVisibleTexts(Items: TStringList; Comp: ISch_Component);
var
    Iter  : ISch_Iterator;
    Param : ISch_Parameter;
begin
    AddVisibleText(Items, Comp.Designator, 'Designator');
    AddVisibleText(Items, Comp.Comment, 'Comment');
    Iter := Comp.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(eParameter));
    Param := Iter.FirstSchObject;
    while Param <> nil do
    begin
        // The comment is a parameter too: listed once, above
        if UpperCase(Param.Name) <> 'COMMENT' then AddVisibleText(Items, Param, Param.Name);
        Param := Iter.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iter);
end;

// Notes the pose of Obj in Poses as 'NAME=x|y|orientation|justification|hidden'
procedure NoteTextPose(Poses: TStringList; Name: String; Obj: ISch_GraphicalObject);
var
    Hidden : String;
begin
    if Obj = nil then Exit;
    if Obj.IsHidden then Hidden := '1' else Hidden := '0';
    Poses.Add(UpperCase(Name) + '=' + IntToStr(Obj.Location.X) + '|' + IntToStr(Obj.Location.Y) + '|' +
              IntToStr(Obj.Orientation) + '|' + IntToStr(Obj.Justification) + '|' + Hidden);
end;

// The poses of Comp's designator and parameters (the comment among them)
procedure NoteTextPoses(Poses: TStringList; Comp: ISch_Component);
var
    Iter  : ISch_Iterator;
    Param : ISch_Parameter;
begin
    NoteTextPose(Poses, 'Designator', Comp.Designator);
    Iter := Comp.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(eParameter));
    Param := Iter.FirstSchObject;
    while Param <> nil do
    begin
        NoteTextPose(Poses, Param.Name, Param);
        Param := Iter.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iter);
end;

// Gives Obj the pose noted under Name, moved by DX, DY. Only the pose: the
// text stays the new item's. Nothing when no pose is noted under Name.
procedure ApplyNotedPose(Poses: TStringList; Name: String; Obj: ISch_GraphicalObject; DX, DY: Integer);
var
    i   : Integer;
    Rec : String;
begin
    if Obj = nil then Exit;
    i := Poses.IndexOfName(UpperCase(Name));
    if i < 0 then Exit;
    Rec := Poses.ValueFromIndex[i];
    Obj.Autoposition := False;
    Obj.Orientation := StrToInt(GetFieldFromPipeString(Rec, 2));
    Obj.Justification := StrToInt(GetFieldFromPipeString(Rec, 3));
    Obj.MoveToXY(StrToInt(GetFieldFromPipeString(Rec, 0)) + DX, StrToInt(GetFieldFromPipeString(Rec, 1)) + DY);
    Obj.IsHidden := GetFieldFromPipeString(Rec, 4) = '1';
end;

// The designator, comment and parameters of Comp take the poses the old
// part's texts of the same names had
procedure ApplyTextPoses(Poses: TStringList; Comp: ISch_Component; DX, DY: Integer);
var
    Iter  : ISch_Iterator;
    Param : ISch_Parameter;
begin
    ApplyNotedPose(Poses, 'Designator', Comp.Designator, DX, DY);
    Iter := Comp.SchIterator_Create;
    Iter.AddFilter_ObjectSet(MkSet(eParameter));
    Param := Iter.FirstSchObject;
    while Param <> nil do
    begin
        ApplyNotedPose(Poses, Param.Name, Param, DX, DY);
        Param := Iter.NextSchObject;
    end;
    Comp.SchIterator_Destroy(Iter);
end;

function SignOf(V: Integer): Integer;
begin
    if V > 0 then Result := 1
    else if V < 0 then Result := -1
    else Result := 0;
end;

// Whether the wires ending at (X, Y) can follow a pin to (TX, TY): each wire
// with a vertex there must end there, and its last segment must run in the
// direction of the move and keep a length, so the move only stretches or
// shortens it. Why says what is not so.
function WireEndMovable(Doc: ISch_Document; X, Y, TX, TY: Integer; var Why: String): Boolean;
var
    Iterator : ISch_Iterator;
    Wire     : ISch_Wire;
    k, NX, NY, Tol, Count : Integer;
begin
    Why := '';
    Count := 0;
    Tol := MilsToCoord(1);
    Iterator := Doc.SchIterator_Create;
    Iterator.AddFilter_ObjectSet(MkSet(eWire));
    Wire := Iterator.FirstSchObject;
    while Wire <> nil do
    begin
        for k := 1 to Wire.VerticesCount do
        begin
            if (Abs(Wire.Vertex[k].X - X) <= Tol) and (Abs(Wire.Vertex[k].Y - Y) <= Tol) then
            begin
                Count := Count + 1;
                if (k > 1) and (k < Wire.VerticesCount) then
                    Why := 'a wire has a corner at the pin'
                else
                begin
                    if k = 1 then
                    begin
                        NX := Wire.Vertex[2].X;
                        NY := Wire.Vertex[2].Y;
                    end
                    else
                    begin
                        NX := Wire.Vertex[k - 1].X;
                        NY := Wire.Vertex[k - 1].Y;
                    end;
                    if (Abs(NX - X) <= Tol) and (Abs(TX - X) <= Tol) then
                    begin
                        if (SignOf(Y - NY) <> SignOf(TY - NY)) or (Abs(TY - NY) <= Tol) then
                            Why := 'the wire is too short for the move';
                    end
                    else if (Abs(NY - Y) <= Tol) and (Abs(TY - Y) <= Tol) then
                    begin
                        if (SignOf(X - NX) <> SignOf(TX - NX)) or (Abs(TX - NX) <= Tol) then
                            Why := 'the wire is too short for the move';
                    end
                    else
                        Why := 'the wire does not run in the direction of the move';
                end;
            end;
        end;
        Wire := Iterator.NextSchObject;
    end;
    Doc.SchIterator_Destroy(Iterator);
    if Count = 0 then Why := 'no wire ends at the pin';
    Result := Why = '';
end;

// Whether (X, Y) is on the stub a pin that went from (PX, PY) to (TX, TY)
// leaves: the segment between the two, its end under the pin left out
function OnStub(PX, PY, TX, TY, X, Y, Tol: Integer): Boolean;
begin
    if (Abs(X - TX) <= Tol) and (Abs(Y - TY) <= Tol) then Result := False
    else if (Abs(X - PX) <= Tol) and (Abs(Y - PY) <= Tol) then Result := True
    else Result := InsideSegment(PX, PY, TX, TY, X, Y, Tol);
end;

// The wire at a pin that went from (X, Y) to (TX, TY) and whose wire end did
// not follow (WireEndMovable). '' when no wire with a vertex at the old place
// touches the new one: the pin has left its wire. Otherwise the pin is on the
// wire still, and its net is whole: 'REMOVED' when the segment between the
// two places, a stub under the pin now, joins nothing else and is taken off
// the sheet (Dry: would be), or else why the wire is kept. The replaced part,
// on the sheet as OldId or NewId, is passed over; its new pins are NewPins.
function SettleWireAtPin(Doc: ISch_Document; OldId, NewId, PinNo: String; NewPins: TStringList;
                         X, Y, TX, TY: Integer; Dry: Boolean): String;
var
    Iterator, PinIter : ISch_Iterator;
    Wire     : ISch_Wire;
    Obj      : ISch_GraphicalObject;
    Comp     : ISch_Component;
    Pin      : ISch_Pin;
    AtOld    : TList;
    P        : TLocation;
    Tol, i, k, n, HotX, HotY : Integer;
    Connected, HeldThere : Boolean;
    Why      : String;
begin
    Result := '';
    Why := '';
    Tol := MilsToCoord(1);
    Connected := False;
    // Whether the pin has something else to meet at its new place
    HeldThere := False;
    AtOld := TList.Create;
    try
        Iterator := Doc.SchIterator_Create;
        Iterator.AddFilter_ObjectSet(MkSet(eWire));
        Wire := Iterator.FirstSchObject;
        while Wire <> nil do
        begin
            n := 0;
            for k := 1 to Wire.VerticesCount do
                if (Abs(Wire.Vertex[k].X - X) <= Tol) and (Abs(Wire.Vertex[k].Y - Y) <= Tol) then n := k;
            if n > 0 then
            begin
                AtOld.Add(Wire);
                if WireTouches(Wire, TX, TY, Tol) then Connected := True;
            end
            else
            begin
                if WireTouches(Wire, TX, TY, Tol) then HeldThere := True;
                if WireTouches(Wire, X, Y, Tol) then Why := 'another wire meets it';
                for k := 1 to Wire.VerticesCount do
                    if OnStub(X, Y, TX, TY, Wire.Vertex[k].X, Wire.Vertex[k].Y, Tol) then
                        Why := 'another wire meets it';
            end;
            Wire := Iterator.NextSchObject;
        end;
        Doc.SchIterator_Destroy(Iterator);
        if not Connected then Exit;

        if AtOld.Count > 1 then
            Why := 'another wire meets it'
        else
        begin
            // n: the end the wire has at the old place, k: the vertex next to it
            Wire := AtOld[0];
            n := 0;
            k := 0;
            if (Abs(Wire.Vertex[1].X - X) <= Tol) and (Abs(Wire.Vertex[1].Y - Y) <= Tol) then
            begin
                n := 1;
                k := 2;
            end
            else if (Abs(Wire.Vertex[Wire.VerticesCount].X - X) <= Tol) and
                    (Abs(Wire.Vertex[Wire.VerticesCount].Y - Y) <= Tol) then
            begin
                n := Wire.VerticesCount;
                k := n - 1;
            end;
            if n = 0 then
                Why := 'the wire has a corner at the old place'
            else if (Abs(Wire.Vertex[k].X - TX) > Tol) or (Abs(Wire.Vertex[k].Y - TY) > Tol) then
                Why := 'the wire turns before the new place';
            if Wire.VerticesCount > 2 then HeldThere := True;
        end;

        if Why = '' then
        begin
            Iterator := Doc.SchIterator_Create;
            Iterator.AddFilter_ObjectSet(MkSet(eJunction, eNetLabel, ePowerObject, ePort, eNoERC, eParameterSet));
            Obj := Iterator.FirstSchObject;
            while Obj <> nil do
            begin
                if OnStub(X, Y, TX, TY, Obj.Location.X, Obj.Location.Y, Tol) then
                begin
                    if Obj.ObjectId = eNetLabel then Why := 'a net label is on it'
                    else if Obj.ObjectId = ePowerObject then Why := 'a power port is on it'
                    else if Obj.ObjectId = eJunction then Why := 'a junction is on it'
                    else if Obj.ObjectId = ePort then Why := 'a port is on it'
                    else if Obj.ObjectId = eNoERC then Why := 'a No ERC marker is on it'
                    else Why := 'a directive is on it';
                end
                else if Obj.ObjectId = ePort then
                begin
                    if PortEndAt(Obj, X, Y, Tol) then Why := 'a port is on it';
                    if PortEndAt(Obj, TX, TY, Tol) then HeldThere := True;
                end
                // One of these alone on a pin's end holds its net, as a port does
                else if (Obj.ObjectId = eNetLabel) or (Obj.ObjectId = ePowerObject) then
                begin
                    if (Abs(Obj.Location.X - TX) <= Tol) and (Abs(Obj.Location.Y - TY) <= Tol) then HeldThere := True;
                end;
                Obj := Iterator.NextSchObject;
            end;
            Doc.SchIterator_Destroy(Iterator);
        end;

        if Why = '' then
        begin
            for i := 0 to NewPins.Count - 1 do
                if NewPins.Names[i] <> PinNo then
                    if OnStub(X, Y, TX, TY, StrToInt(GetFieldFromPipeString(NewPins.ValueFromIndex[i], 0)),
                              StrToInt(GetFieldFromPipeString(NewPins.ValueFromIndex[i], 1)), Tol) then
                        Why := 'another pin is on it';
            Iterator := Doc.SchIterator_Create;
            Iterator.AddFilter_ObjectSet(MkSet(eSchComponent));
            Comp := Iterator.FirstSchObject;
            while Comp <> nil do
            begin
                if (Comp.UniqueId <> OldId) and (Comp.UniqueId <> NewId) then
                begin
                    PinIter := Comp.SchIterator_Create;
                    PinIter.AddFilter_ObjectSet(MkSet(ePin));
                    Pin := PinIter.FirstSchObject;
                    while Pin <> nil do
                    begin
                        if ((Pin.OwnerPartId = 0) or (Pin.OwnerPartId = Comp.CurrentPartID)) and
                           (Pin.OwnerPartDisplayMode = Comp.DisplayMode) then
                        begin
                            GetPinHotEnd(Pin, HotX, HotY);
                            if OnStub(X, Y, TX, TY, HotX, HotY, Tol) then Why := 'another pin is on it';
                            if (Abs(HotX - TX) <= Tol) and (Abs(HotY - TY) <= Tol) then HeldThere := True;
                        end;
                        Pin := PinIter.NextSchObject;
                    end;
                    Comp.SchIterator_Destroy(PinIter);
                end;
                Comp := Iterator.NextSchObject;
            end;
            Doc.SchIterator_Destroy(Iterator);
        end;
        if (Why = '') and (not HeldThere) then
            Why := 'no other wire, pin, port, power port or net label is at its far end';

        if Why <> '' then
        begin
            Result := Why;
            Exit;
        end;
        Result := 'REMOVED';
        if Dry then Exit;
        if Wire.VerticesCount = 2 then
            SchRemove(Doc, Wire)
        else
        begin
            // The wire goes on from the vertex under the pin
            SchBeginModify(Wire);
            if n = 1 then
                for i := 1 to Wire.VerticesCount - 1 do
                begin
                    P := Wire.Vertex[i + 1];
                    Wire.Vertex[i] := P;
                end;
            Wire.VerticesCount := Wire.VerticesCount - 1;
            SchEndModify(Wire);
        end;
    finally
        AtOld.Free;
    end;
end;

// One pin of a replace_component report
function ReplacePinJSON(Pin: String; OldRec: String; NewRec: String): String;
var
    Item : TStringList;
begin
    Item := TStringList.Create;
    try
        AddJSONProperty(Item, 'pin', Pin);
        AddJSONProperty(Item, 'name', GetFieldFromPipeString(OldRec, 3));
        AddJSONProperty(Item, 'new_name', GetFieldFromPipeString(NewRec, 3));
        AddJSONInteger(Item, 'old_x', StrToInt(GetFieldFromPipeString(OldRec, 0)));
        AddJSONInteger(Item, 'old_y', StrToInt(GetFieldFromPipeString(OldRec, 1)));
        AddJSONInteger(Item, 'new_x', StrToInt(GetFieldFromPipeString(NewRec, 0)));
        AddJSONInteger(Item, 'new_y', StrToInt(GetFieldFromPipeString(NewRec, 1)));
        AddJSONInteger(Item, 'old_direction', StrToInt(GetFieldFromPipeString(OldRec, 2)));
        AddJSONInteger(Item, 'new_direction', StrToInt(GetFieldFromPipeString(NewRec, 2)));
        Result := BuildJSONObject(Item, 2);
    finally
        Item.Free;
    end;
end;

// The workspace library a REPLACE record loads from: its own, or else the
// old part's library name ('' when the part is not on the sheet)
function ReplaceWorkspace(Doc: ISch_Document; Rec: String): String;
var
    Old       : ISch_Component;
    Ambiguous : Boolean;
begin
    Result := GetFieldFromPipeString(Rec, 3);
    if Result <> '' then Exit;
    Old := FindSchComponent(Doc, GetFieldFromPipeString(Rec, 1),
                            StrToInt(GetFieldFromPipeString(Rec, 2)), Ambiguous);
    if Old <> nil then Result := Old.SourceLibraryName;
end;

// Loads the items of the REPLACE records in Spec before the edit starts,
// as the replacement script that kept the parts' unique IDs did: one entry
// per REPLACE record in SchReplaceSlots, the index of its part in
// SchReplaceLoaded or -1 when it could not be loaded
procedure PreloadReplacements(Doc: ISch_Document; Spec: TStringList);
var
    i    : Integer;
    NewC : ISch_Component;
    Why  : String;
begin
    for i := 0 to Spec.Count - 1 do
    begin
        if GetFieldFromPipeString(Spec[i], 0) <> 'REPLACE' then Continue;
        NewC := nil;
        Why := '';
        try
            // A symbol library file is read as place_component reads it.
            // 4: the library is named by its workspace (vault) name
            if GetFieldFromPipeString(Spec[i], 7) <> '' then
                NewC := LoadLibSymbol(GetFieldFromPipeString(Spec[i], 7), GetFieldFromPipeString(Spec[i], 4), Why)
            else
                NewC := SchServer.LoadComponent(4, ReplaceWorkspace(Doc, Spec[i]), GetFieldFromPipeString(Spec[i], 4));
        except
            NewC := nil;
        end;
        SchReplaceWhy.Add(Why);
        if NewC = nil then
            SchReplaceSlots.Add('-1')
        else
        begin
            SchReplaceLoaded.Add(NewC);
            SchReplaceSlots.Add(IntToStr(SchReplaceLoaded.Count - 1));
        end;
    end;
end;

// REPLACE|designator|part|workspace|item|keep_pin|dry_run|library
// Replaces a placed part by an item of a workspace library, or by the symbol
// named item of the symbol library file library, step by step as
// the replacement script that kept the parts' unique IDs did: the item is
// loaded before the edit starts (PreloadReplacements); the old part is
// removed; the new one gets the old one's rotation, place, designator and
// unique ID before it is registered; then its designator, comment and the
// parameters the old part had under the same names get the old texts' place,
// direction, justification and visibility. Mirroring and the keep_pin shift of a
// mirrored part come after registering: before, mirroring only sets the
// flag. The parameters, comment text and footprints are the item's own.
// Pins are matched by number. keep_pin keeps that pin's connection point
// where it was; wire ends at the other pins follow them when the wire runs
// in the direction of the move. A pin that lands on its old wire keeps its
// net: the stub under it goes, or the wire is reported as kept
// (SettleWireAtPin). A unique ID Altium does not keep is
// reported, not refused: a board update links the part by its designator.
// Old pins, new pins, moved and unmoved wire ends, footprints, the unique
// IDs and the shown texts go to SchEditDetails. dry_run changes nothing; a
// mirrored part's new positions are then unmirrored.
function ReplaceSchComponent(Doc: ISch_Document; Rec: String; var Msg: String): Boolean;
var
    Old, NewC  : ISch_Component;
    Ambiguous, Dry, PosFinal, Mirrored : Boolean;
    Workspace, Item, KeepPin, Pin, Why, Settled, UId, NewId, Des, OldRec, NewRec, Turned : String;
    LocX, LocY, Orient, Slot : Integer;
    OldPins, NewPins, Detail, PinItems, Moved, Unmoved, Removed, Kept, Texts, Entry, UIdItem, Poses : TStringList;
    i, DX, DY, OX, OY, NX, NY, Tol : Integer;
begin
    Result := False;
    // The record's place among the call's REPLACE records, whether it runs or not
    SchReplaceNext := SchReplaceNext + 1;
    Old := FindSchComponent(Doc, GetFieldFromPipeString(Rec, 1),
                            StrToInt(GetFieldFromPipeString(Rec, 2)), Ambiguous);
    if Old = nil then
    begin
        Msg := 'no component ' + GetFieldFromPipeString(Rec, 1) + ' on the sheet';
        Exit;
    end;
    if Ambiguous then
    begin
        Msg := GetFieldFromPipeString(Rec, 1) + ' has several parts on the sheet; multi-part parts are not replaced';
        Exit;
    end;
    Workspace := ReplaceWorkspace(Doc, Rec);
    Item := GetFieldFromPipeString(Rec, 4);
    KeepPin := GetFieldFromPipeString(Rec, 5);
    Dry := GetFieldFromPipeString(Rec, 6) = '1';
    NewC := nil;
    Slot := StrToIntDef(SchReplaceSlots[SchReplaceNext - 1], -1);
    if Slot >= 0 then NewC := SchReplaceLoaded.Items[Slot];
    if NewC = nil then
    begin
        if SchReplaceWhy[SchReplaceNext - 1] <> '' then
            Msg := SchReplaceWhy[SchReplaceNext - 1]
        else
            Msg := 'could not load ' + Item + ' from the workspace library "' + Workspace + '"';
        Exit;
    end;
    Tol := MilsToCoord(1);
    OldPins := TStringList.Create;
    NewPins := TStringList.Create;
    Detail := TStringList.Create;
    PinItems := TStringList.Create;
    Moved := TStringList.Create;
    Unmoved := TStringList.Create;
    Removed := TStringList.Create;
    Kept := TStringList.Create;
    Texts := TStringList.Create;
    Entry := TStringList.Create;
    UIdItem := TStringList.Create;
    Poses := TStringList.Create;
    try
        if HasSeveralParts(Old) or HasSeveralParts(NewC) then
        begin
            Msg := 'multi-part parts are not replaced';
            Exit;
        end;
        if not CollectPinHots(Old, OldPins) then
        begin
            Msg := Old.Designator.Text + ' has a pin number twice; pins cannot be matched by number';
            Exit;
        end;
        if not CollectPinHots(NewC, NewPins) then
        begin
            Msg := Item + ' has a pin number twice; pins cannot be matched by number';
            Exit;
        end;
        for i := 0 to OldPins.Count - 1 do
            if NewPins.IndexOfName(OldPins.Names[i]) < 0 then
                Msg := Msg + ' ' + OldPins.Names[i];
        if (Msg <> '') or (OldPins.Count <> NewPins.Count) then
        begin
            Msg := 'the pins differ: ' + Old.Designator.Text + ' has ' + IntToStr(OldPins.Count) + ', ' + Item +
                   ' has ' + IntToStr(NewPins.Count) + '; missing in ' + Item + ':' + Msg + '. Nets would be lost';
            Exit;
        end;
        if (KeepPin <> '') and (OldPins.IndexOfName(KeepPin) < 0) then
        begin
            Msg := Old.Designator.Text + ' has no pin ' + KeepPin;
            Exit;
        end;

        // Recorded before the old part leaves the sheet
        Des := Old.Designator.Text;
        UId := Old.UniqueId;
        LocX := Old.Location.X;
        LocY := Old.Location.Y;
        Orient := Old.Orientation;
        Mirrored := Old.IsMirrored;
        NoteTextPoses(Poses, Old);
        AddJSONProperty(Detail, 'op', 'replace_component');
        AddJSONProperty(Detail, 'designator', Des);
        // A part from a library file came from no workspace
        if GetFieldFromPipeString(Rec, 7) = '' then AddJSONProperty(Detail, 'workspace', Workspace);
        AddJSONProperty(Detail, 'old_item', Old.DesignItemId);
        AddJSONProperty(Detail, 'new_item', NewC.DesignItemId);
        AddJSONProperty(Detail, 'old_footprint', CurrentFootprint(Old));
        AddJSONProperty(Detail, 'old_comment', Old.Comment.Text);
        AddJSONProperty(Detail, 'new_comment', NewC.Comment.Text);
        AddJSONInteger(Detail, 'orientation', Orient);
        AddJSONBoolean(Detail, 'mirrored', Mirrored);
        AddJSONBoolean(Detail, 'dry_run', Dry);
        PosFinal := not (Dry and Mirrored);
        AddJSONBoolean(Detail, 'positions_final', PosFinal);

        // The pose of an unmirrored part, worked out before anything changes:
        // rotation and place take effect on a part not yet registered
        NewC.Orientation := Orient;
        NewC.MoveToXY(LocX, LocY);
        CollectPinHots(NewC, NewPins);
        DX := 0;
        DY := 0;
        if not Mirrored then
        begin
            if KeepPin <> '' then
            begin
                OldRec := OldPins.Values[KeepPin];
                NewRec := NewPins.Values[KeepPin];
                DX := StrToInt(GetFieldFromPipeString(OldRec, 0)) - StrToInt(GetFieldFromPipeString(NewRec, 0));
                DY := StrToInt(GetFieldFromPipeString(OldRec, 1)) - StrToInt(GetFieldFromPipeString(NewRec, 1));
                if (DX <> 0) or (DY <> 0) then
                begin
                    NewC.MoveToXY(LocX + DX, LocY + DY);
                    CollectPinHots(NewC, NewPins);
                end;
            end;
            // Every pin must point the way it did, or wires would meet the body
            for i := 0 to OldPins.Count - 1 do
            begin
                Pin := OldPins.Names[i];
                if GetFieldFromPipeString(OldPins.Values[Pin], 2) <> GetFieldFromPipeString(NewPins.Values[Pin], 2) then
                    Msg := Msg + ' ' + Pin;
            end;
            if Msg <> '' then
            begin
                Msg := 'in ' + Item + ' these pins point another way than in ' + Des + ':' + Msg +
                       '. Nothing was changed';
                Exit;
            end;
        end;
        NewC.Designator.Text := Des;

        if not Dry then
        begin
            SchRemove(Doc, Old);
            NewC.UniqueId := UId;
            SchRegister(Doc, NewC);
            SchBeginModify(NewC);
            if Mirrored then
            begin
                // Mirror is the editor's X key
                NewC.Mirror(NewC.Location);
                if NewC.Orientation <> Orient then NewC.Orientation := Orient;
                CollectPinHots(NewC, NewPins);
                if KeepPin <> '' then
                begin
                    OldRec := OldPins.Values[KeepPin];
                    NewRec := NewPins.Values[KeepPin];
                    DX := StrToInt(GetFieldFromPipeString(OldRec, 0)) - StrToInt(GetFieldFromPipeString(NewRec, 0));
                    DY := StrToInt(GetFieldFromPipeString(OldRec, 1)) - StrToInt(GetFieldFromPipeString(NewRec, 1));
                    if (DX <> 0) or (DY <> 0) then
                    begin
                        NewC.MoveByXY(DX, DY);
                        CollectPinHots(NewC, NewPins);
                    end;
                end;
            end;
            ApplyTextPoses(Poses, NewC, DX, DY);
            SchEndModify(NewC);
            NewId := NewC.UniqueId;
            AddJSONProperty(UIdItem, 'old', UId);
            AddJSONProperty(UIdItem, 'new', NewId);
            AddJSONBoolean(UIdItem, 'kept', NewId = UId);
            Detail.Add('"unique_id": ' + BuildJSONObject(UIdItem, 1));
            AddJSONBoolean(Detail, 'mirrored_as_before', NewC.IsMirrored = Mirrored);
        end;

        // A dry run shows the texts where a real run puts them (an unmirrored
        // part's pose is final already; the part is not on the sheet)
        if Dry and PosFinal then ApplyTextPoses(Poses, NewC, DX, DY);

        // A mirrored part is checked once placed: reported, not undone
        Turned := '';
        if PosFinal then
            for i := 0 to OldPins.Count - 1 do
            begin
                Pin := OldPins.Names[i];
                if GetFieldFromPipeString(OldPins.Values[Pin], 2) <> GetFieldFromPipeString(NewPins.Values[Pin], 2) then
                    Turned := Turned + ' ' + Pin;
            end;
        AddJSONProperty(Detail, 'pins_pointing_another_way', Trim(Turned));

        // Wire ends follow the pins that moved
        for i := 0 to OldPins.Count - 1 do
        begin
            Pin := OldPins.Names[i];
            OldRec := OldPins.Values[Pin];
            NewRec := NewPins.Values[Pin];
            PinItems.Add(ReplacePinJSON(Pin, OldRec, NewRec));
            if not PosFinal then Continue;
            OX := StrToInt(GetFieldFromPipeString(OldRec, 0));
            OY := StrToInt(GetFieldFromPipeString(OldRec, 1));
            NX := StrToInt(GetFieldFromPipeString(NewRec, 0));
            NY := StrToInt(GetFieldFromPipeString(NewRec, 1));
            if (Abs(NX - OX) <= Tol) and (Abs(NY - OY) <= Tol) then Continue;
            Entry.Clear;
            AddJSONProperty(Entry, 'pin', Pin);
            AddJSONInteger(Entry, 'from_x', OX);
            AddJSONInteger(Entry, 'from_y', OY);
            AddJSONInteger(Entry, 'to_x', NX);
            AddJSONInteger(Entry, 'to_y', NY);
            Why := '';
            // MoveWireVertex sets Why only when it refuses
            if WireEndMovable(Doc, OX, OY, NX, NY, Why) and (not Dry) then
                MoveWireVertex(Doc, 'WIREVTX|' + IntToStr(OX) + '|' + IntToStr(OY) + '|' +
                               IntToStr(NX) + '|' + IntToStr(NY), Why);
            if Why = '' then
                Moved.Add(BuildJSONObject(Entry, 2))
            else
            begin
                Settled := SettleWireAtPin(Doc, UId, NewC.UniqueId, Pin, NewPins, OX, OY, NX, NY, Dry);
                if Settled = 'REMOVED' then
                    Removed.Add(BuildJSONObject(Entry, 2))
                else if Settled <> '' then
                begin
                    AddJSONProperty(Entry, 'reason', Settled);
                    Kept.Add(BuildJSONObject(Entry, 2));
                end
                else
                begin
                    AddJSONProperty(Entry, 'reason', Why);
                    Unmoved.Add(BuildJSONObject(Entry, 2));
                end;
            end;
        end;
        Detail.Add(BuildJSONArray(PinItems, 'pins', 1));
        Detail.Add(BuildJSONArray(Moved, 'wires_moved', 1));
        Detail.Add(BuildJSONArray(Unmoved, 'wires_not_moved', 1));
        Detail.Add(BuildJSONArray(Removed, 'wires_removed', 1));
        Detail.Add(BuildJSONArray(Kept, 'wires_kept', 1));
        // Read last: on a real run, from the part as placed
        AddJSONProperty(Detail, 'new_footprint', CurrentFootprint(NewC));
        AddJSONProperty(Detail, 'new_footprints', FootprintNames(NewC));
        AddVisibleTexts(Texts, NewC);
        Detail.Add(BuildJSONArray(Texts, 'shown_texts', 1));
        SchEditDetails.Add(BuildJSONObject(Detail, 1));
        Result := True;
    finally
        OldPins.Free;
        NewPins.Free;
        Detail.Free;
        PinItems.Free;
        Moved.Free;
        Unmoved.Free;
        Removed.Free;
        Kept.Free;
        Texts.Free;
        Entry.Free;
        UIdItem.Free;
        Poses.Free;
    end;
end;

function ApplySchEdit(Doc: ISch_Document; Rec: String; var Msg: String): Boolean;
var
    Kind       : String;
    Comp       : ISch_Component;
    Obj        : ISch_GraphicalObject;
    Ambiguous  : Boolean;
    fld, vtx, n, Want : Integer;
begin
    Result := False;
    Msg := '';
    Kind := GetFieldFromPipeString(Rec, 0);

    if (Kind = 'MOVE') or (Kind = 'DELETE') or (Kind = 'PARAM') or (Kind = 'TEXT') then
    begin
        // MOVE|des|part|x|y|rot|mirror  DELETE|des|part  PARAM|des|part|name|value|visible
        // TEXT|des|part|name|x|y|justification|orientation|visible   (-1: keep)
        Comp := FindSchComponent(Doc, GetFieldFromPipeString(Rec, 1),
                                 StrToInt(GetFieldFromPipeString(Rec, 2)), Ambiguous);
        if Comp = nil then
        begin
            Msg := 'no component ' + GetFieldFromPipeString(Rec, 1) + ' on the sheet';
            Exit;
        end;
        if Ambiguous then
        begin
            Msg := GetFieldFromPipeString(Rec, 1) + ' has several parts on the sheet; give "part"';
            Exit;
        end;
    end;

    if Kind = 'MOVE' then
    begin
        SchBeginModify(Comp);
        Want := StrToInt(GetFieldFromPipeString(Rec, 5));
        if Want >= 0 then Comp.Orientation := Want;
        Want := StrToInt(GetFieldFromPipeString(Rec, 6));
        // Mirror is the editor's X key; IsMirrored alone only changes the flag
        if (Want >= 0) and ((Want = 1) <> Comp.IsMirrored) then Comp.Mirror(Comp.Location);
        // MoveByXY, not Location, so the part's text travels with it
        if GetFieldFromPipeString(Rec, 3) <> '' then
            Comp.MoveByXY(StrToInt(GetFieldFromPipeString(Rec, 3)) - Comp.Location.X,
                          StrToInt(GetFieldFromPipeString(Rec, 4)) - Comp.Location.Y);
        SchEndModify(Comp);
        Result := True;
    end
    else if Kind = 'DELETE' then
    begin
        SchRemove(Doc, Comp);
        Result := True;
    end
    else if Kind = 'PARAM' then
    begin
        SetSchParameter(Comp, GetFieldFromPipeString(Rec, 3), GetFieldFromPipeString(Rec, 4),
                        StrToInt(GetFieldFromPipeString(Rec, 5)));
        Result := True;
    end
    else if Kind = 'TEXT' then
    begin
        Obj := FindSchText(Comp, GetFieldFromPipeString(Rec, 3));
        if Obj = nil then
        begin
            Msg := GetFieldFromPipeString(Rec, 1) + ' has no ' + GetFieldFromPipeString(Rec, 3);
            Exit;
        end;
        SchBeginModify(Obj);
        Obj.Autoposition := False;
        if GetFieldFromPipeString(Rec, 4) <> '' then
            Obj.MoveToXY(StrToInt(GetFieldFromPipeString(Rec, 4)), StrToInt(GetFieldFromPipeString(Rec, 5)));
        Want := StrToInt(GetFieldFromPipeString(Rec, 6));
        if Want >= 0 then Obj.Justification := Want;
        Want := StrToInt(GetFieldFromPipeString(Rec, 7));
        if Want >= 0 then Obj.Orientation := Want;
        Want := StrToInt(GetFieldFromPipeString(Rec, 8));
        if Want >= 0 then Obj.IsHidden := Want = 0;
        SchEndModify(Obj);
        Result := True;
    end
    else if Kind = 'WIRE' then
    begin
        // WIRE|x1|y1|x2|y2|...
        Obj := SchServer.SchObjectFactory(eWire, eCreate_GlobalCopy);
        Obj.Location := Point(StrToInt(GetFieldFromPipeString(Rec, 1)), StrToInt(GetFieldFromPipeString(Rec, 2)));
        fld := 1;
        vtx := 0;
        while GetFieldFromPipeString(Rec, fld) <> '' do
        begin
            vtx := vtx + 1;
            Obj.InsertVertex := vtx;
            Obj.SetState_Vertex(vtx, Point(StrToInt(GetFieldFromPipeString(Rec, fld)),
                                           StrToInt(GetFieldFromPipeString(Rec, fld + 1))));
            fld := fld + 2;
        end;
        SchRegister(Doc, Obj);
        Result := True;
    end
    else if Kind = 'LABEL' then
    begin
        // LABEL|x|y|orientation|justification|text
        Obj := SchServer.SchObjectFactory(eNetLabel, eCreate_GlobalCopy);
        Obj.Location := Point(StrToInt(GetFieldFromPipeString(Rec, 1)), StrToInt(GetFieldFromPipeString(Rec, 2)));
        Obj.Orientation := StrToInt(GetFieldFromPipeString(Rec, 3));
        Obj.Justification := StrToInt(GetFieldFromPipeString(Rec, 4));
        Obj.Text := GetFieldFromPipeString(Rec, 5);
        SchRegister(Doc, Obj);
        Result := True;
    end
    else if Kind = 'POWER' then
    begin
        // POWER|x|y|orientation|style|show name|text
        Obj := SchServer.SchObjectFactory(ePowerObject, eCreate_GlobalCopy);
        Obj.Location := Point(StrToInt(GetFieldFromPipeString(Rec, 1)), StrToInt(GetFieldFromPipeString(Rec, 2)));
        Obj.Orientation := StrToInt(GetFieldFromPipeString(Rec, 3));
        Obj.Style := StrToInt(GetFieldFromPipeString(Rec, 4));
        Obj.ShowNetName := GetFieldFromPipeString(Rec, 5) = '1';
        Obj.Text := GetFieldFromPipeString(Rec, 6);
        SchRegister(Doc, Obj);
        Result := True;
    end
    else if Kind = 'PORT' then
    begin
        // PORT|x|y|iotype|style|width|name: x, y is the port's left (or
        // bottom) end; a width other than 0 turns auto size off, so the
        // port keeps its length and the end a wire meets stays put
        Obj := SchServer.SchObjectFactory(ePort, eCreate_GlobalCopy);
        Obj.Location := Point(StrToInt(GetFieldFromPipeString(Rec, 1)), StrToInt(GetFieldFromPipeString(Rec, 2)));
        Obj.IOType := StrToInt(GetFieldFromPipeString(Rec, 3));
        Obj.Style := StrToInt(GetFieldFromPipeString(Rec, 4));
        Obj.Name := GetFieldFromPipeString(Rec, 6);
        if StrToInt(GetFieldFromPipeString(Rec, 5)) > 0 then
        begin
            Obj.AutoSize := False;
            Obj.Width := StrToInt(GetFieldFromPipeString(Rec, 5));
        end;
        SchRegister(Doc, Obj);
        Result := True;
    end
    else if (Kind = 'JUNCTION') or (Kind = 'NOERC') then
    begin
        if Kind = 'JUNCTION' then
            Obj := SchServer.SchObjectFactory(eJunction, eCreate_GlobalCopy)
        else
            Obj := SchServer.SchObjectFactory(eNoERC, eCreate_GlobalCopy);
        Obj.Location := Point(StrToInt(GetFieldFromPipeString(Rec, 1)), StrToInt(GetFieldFromPipeString(Rec, 2)));
        // JUNCTION|x|y|color: an optional colour (0x00BBGGRR); without it
        // the user's preference for manual junctions stays
        if GetFieldFromPipeString(Rec, 3) <> '' then
            Obj.Color := StrToInt(GetFieldFromPipeString(Rec, 3));
        // A No ERC marker suppresses every violation at its point, whatever
        // the user's default for new markers (which may list only some kinds)
        if Kind = 'NOERC' then Obj.SuppressAll := True;
        SchRegister(Doc, Obj);
        Result := True;
    end
    else if Kind = 'DELETE_AT' then
    begin
        // DELETE_AT|kind|x|y|text
        n := DeleteSchObjectsAt(Doc, GetFieldFromPipeString(Rec, 1), StrToInt(GetFieldFromPipeString(Rec, 2)),
                                StrToInt(GetFieldFromPipeString(Rec, 3)), GetFieldFromPipeString(Rec, 4));
        if n = 0 then
            Msg := 'nothing of kind ' + GetFieldFromPipeString(Rec, 1) + ' at that point'
        else
            Result := True;
    end
    else if Kind = 'PLACE' then
        Result := PlaceSchComponent(Doc, Rec, Msg)
    else if Kind = 'REPLACE' then
        Result := ReplaceSchComponent(Doc, Rec, Msg)
    else if Kind = 'SHEETSYM' then
        Result := EditSheetSymbol(Doc, Rec, Msg)
    else if Kind = 'SHEETENTRY' then
        Result := EditSheetEntry(Doc, Rec, Msg)
    else if Kind = 'WIREVTX' then
        Result := MoveWireVertex(Doc, Rec, Msg)
    else if Kind = 'LABELMOVE' then
        Result := MoveNetLabel(Doc, Rec, Msg)
    else
        Msg := 'unknown edit ' + Kind;
end;

// The placed pins of a sheet's components, live from Altium: designator,
// part, pin number and name, its connection point (hot end) in internal
// units, electrical type and whether it is hidden. Designators is
// '|U1|R3|' or '' for every component. Only the pins of the part and display
// mode each component shows are on the sheet.
function GetSchematicPins(SheetPath: String; Designators: String): String;
var
    Doc       : ISch_Document;
    ServerDoc : IServerDocument;
    Iter, PinIter : ISch_Iterator;
    Comp      : ISch_Component;
    Pin       : ISch_Pin;
    HotX, HotY, Count : Integer;
    Items, Item, Props : TStringList;
begin
    Doc := SchServer.GetSchDocumentByPath(SheetPath);
    if Doc = nil then
    begin
        if not FileExists(SheetPath) then
        begin
            Result := 'ERROR: Sheet not found: ' + SheetPath;
            Exit;
        end;
        // Opened and shown the way EditSchematic opens a closed sheet
        ServerDoc := Client.OpenDocument('SCH', SheetPath);
        if ServerDoc <> nil then Client.ShowDocument(ServerDoc);
        Doc := SchServer.GetSchDocumentByPath(SheetPath);
    end;
    if Doc = nil then
    begin
        Result := 'ERROR: Altium could not open the sheet ' + SheetPath;
        Exit;
    end;
    Designators := UpperCase(Designators);
    Items := TStringList.Create;
    Item := TStringList.Create;
    Props := TStringList.Create;
    try
        Count := 0;
        Iter := Doc.SchIterator_Create;
        Iter.AddFilter_ObjectSet(MkSet(eSchComponent));
        Comp := Iter.FirstSchObject;
        while Comp <> nil do
        begin
            if (Designators = '') or (Pos('|' + UpperCase(Comp.Designator.Text) + '|', Designators) > 0) then
            begin
                PinIter := Comp.SchIterator_Create;
                PinIter.AddFilter_ObjectSet(MkSet(ePin));
                Pin := PinIter.FirstSchObject;
                while Pin <> nil do
                begin
                    if ((Pin.OwnerPartId = 0) or (Pin.OwnerPartId = Comp.CurrentPartID)) and
                       (Pin.OwnerPartDisplayMode = Comp.DisplayMode) then
                    begin
                        GetPinHotEnd(Pin, HotX, HotY);
                        Item.Clear;
                        AddJSONProperty(Item, 'designator', Comp.Designator.Text);
                        AddJSONInteger(Item, 'part', Comp.CurrentPartID);
                        AddJSONProperty(Item, 'pin', Pin.Designator);
                        AddJSONProperty(Item, 'name', Pin.Name);
                        AddJSONInteger(Item, 'x', HotX);
                        AddJSONInteger(Item, 'y', HotY);
                        AddJSONInteger(Item, 'electrical', Pin.Electrical);
                        AddJSONBoolean(Item, 'hidden', Pin.IsHidden);
                        Items.Add(BuildJSONObject(Item, 1));
                        Count := Count + 1;
                    end;
                    Pin := PinIter.NextSchObject;
                end;
                Comp.SchIterator_Destroy(PinIter);
            end;
            Comp := Iter.NextSchObject;
        end;
        Doc.SchIterator_Destroy(Iter);
        AddJSONBoolean(Props, 'success', True);
        AddJSONInteger(Props, 'count', Count);
        if Items.Count > 0 then Props.Add(BuildJSONArray(Items, 'pins')) else Props.Add('"pins": []');
        Result := BuildJSONObject(Props);
    finally
        Items.Free;
        Item.Free;
        Props.Free;
    end;
end;

function EditSchematic(SheetPath: String; SpecPath: String; Save: Boolean): String;
var
    Doc       : ISch_Document;
    ServerDoc : IServerDocument;
    Spec, Errors, Props : TStringList;
    i, Applied : Integer;
    Msg       : String;
    Ok, Changes : Boolean;
begin
    if not FileExists(SpecPath) then
    begin
        Result := 'ERROR: edit spec not found';
        Exit;
    end;
    Doc := SchServer.GetSchDocumentByPath(SheetPath);
    if Doc = nil then
    begin
        if not FileExists(SheetPath) then
        begin
            Result := 'ERROR: Sheet not found: ' + SheetPath;
            Exit;
        end;
        ServerDoc := Client.OpenDocument('SCH', SheetPath);
        if ServerDoc <> nil then Client.ShowDocument(ServerDoc);
        Doc := SchServer.GetSchDocumentByPath(SheetPath);
    end;
    if (Doc = nil) or (Doc.ObjectID <> eSheet) then
    begin
        Result := 'ERROR: ' + SheetPath + ' is not a schematic sheet that could be opened';
        Exit;
    end;

    Spec := TStringList.Create;
    Errors := TStringList.Create;
    Props := TStringList.Create;
    SchEditDetails := TStringList.Create;
    SchReplaceLoaded := TInterfaceList.Create;
    SchReplaceSlots := TStringList.Create;
    SchReplaceWhy := TStringList.Create;
    SchReplaceNext := 0;
    try
        Spec.LoadFromFile(SpecPath);
        Applied := 0;
        // Only dry runs (REPLACE|...|1) leave the sheet as it was: not
        // marked modified, not saved
        Changes := False;
        for i := 0 to Spec.Count - 1 do
            if (Trim(Spec[i]) <> '') and not ((GetFieldFromPipeString(Spec[i], 0) = 'REPLACE') and
                                              (GetFieldFromPipeString(Spec[i], 6) = '1')) then
                Changes := True;
        PreloadReplacements(Doc, Spec);
        // PostProcess must run whatever happens, or Altium's undo stays broken
        SchServer.ProcessControl.PreProcess(Doc, '');
        try
            for i := 0 to Spec.Count - 1 do
            begin
                if Trim(Spec[i]) = '' then Continue;
                Ok := False;
                Msg := '';
                try
                    Ok := ApplySchEdit(Doc, Spec[i], Msg);
                except
                    Msg := 'failed: ' + ExceptionMessage;
                end;
                if Ok then
                    Applied := Applied + 1
                else
                    Errors.Add('"' + JSONEscapeString('operation ' + IntToStr(i + 1) + ': ' + Msg) + '"');
            end;
        finally
            SchServer.ProcessControl.PostProcess(Doc, '');
        end;
        Doc.GraphicallyInvalidate;
        if Changes and Save then
        begin
            ServerDoc := Client.GetDocumentByPath(SheetPath);
            if ServerDoc <> nil then
            begin
                ServerDoc.SetModified(True);
                ServerDoc.DoFileSave('');
            end;
        end
        else if Changes then
            MarkDocumentModified(SheetPath);

        // The run itself succeeded; the server marks the result failed when
        // an operation did, keeping these details
        AddJSONBoolean(Props, 'success', True);
        AddJSONProperty(Props, 'sheet', Doc.DocumentName);
        AddJSONInteger(Props, 'applied', Applied);
        AddJSONBoolean(Props, 'saved', Changes and Save);
        Props.Add(BuildJSONArray(Errors, 'errors'));
        if SchEditDetails.Count > 0 then Props.Add(BuildJSONArray(SchEditDetails, 'details'));
        Result := BuildJSONObject(Props);
    finally
        Spec.Free;
        Errors.Free;
        Props.Free;
        SchEditDetails.Free;
        SchEditDetails := nil;
        SchReplaceLoaded.Free;
        SchReplaceLoaded := nil;
        SchReplaceSlots.Free;
        SchReplaceSlots := nil;
        SchReplaceWhy.Free;
        SchReplaceWhy := nil;
    end;
end;
