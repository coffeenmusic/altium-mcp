// Helper function to remove characters from a string
function RemoveChar(const S: String; C: Char): String;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to Length(S) do
    if S[I] <> C then
      Result := Result + S[I];
end;

// JSON utility functions for Altium MCP Bridge

function TrimJSON(InputStr: String): String;
begin
  // Remove quotes and commas
  Result := InputStr;
  Result := RemoveChar(Result, '"');
  Result := RemoveChar(Result, ',');
  // Trim whitespace
  Result := Trim(Result);
end;

// Helper function to escape JSON strings. Walks the string one character at a
// time instead of chaining StringReplace, and writes every non-ASCII character
// as \uXXXX, so the response is pure ASCII whatever codepage SaveToFile uses.
// (A description with curly quotes and a trademark sign came out with a bare
// double quote and broke every tool that dumps all components.)
function JSONEscapeChars(const S: String): String;
var
    i, Code : Integer;
    Hex : String;
begin
    Result := '';
    Hex := '0123456789ABCDEF';
    for i := 1 to Length(S) do
    begin
        Code := Ord(S[i]);
        if (Code = 34) then
            Result := Result + '\"'
        else if (Code = 92) then
            Result := Result + '\\'
        else if (Code = 10) then
            Result := Result + '\n'
        else if (Code = 13) then
        begin
            // CRLF is one line break; a lone CR is one too
            if not ((i < Length(S)) and (Ord(S[i + 1]) = 10)) then
                Result := Result + '\n';
        end
        else if (Code = 9) then
            Result := Result + '\t'
        else if (Code < 32) or (Code > 126) then
            Result := Result + '\u'
                + Copy(Hex, (Code div 4096) + 1, 1)
                + Copy(Hex, ((Code div 256) mod 16) + 1, 1)
                + Copy(Hex, ((Code div 16) mod 16) + 1, 1)
                + Copy(Hex, (Code mod 16) + 1, 1)
        else
            Result := Result + S[i];
    end;
end;

// JSONEscapeChars for text of any length. Appending one character at a time
// to the result copies the whole result each time, so a 300 KB reply (the
// layout of a routed board) took most of a minute. Long text is escaped line
// by line instead: a line of plain characters is taken as it is, any other
// goes through JSONEscapeChars, and the lines are joined in one step. A line
// break of any kind comes out as \n, as before.
function JSONEscapeString(const S: String): String;
var
    Lines : TStringList;
    Line  : String;
    i, j, Code, Last : Integer;
    Plain : Boolean;
begin
    if Length(S) <= 512 then
    begin
        Result := JSONEscapeChars(S);
        Exit;
    end;
    Lines := TStringList.Create;
    try
        Lines.Text := S;
        for i := 0 to Lines.Count - 1 do
        begin
            Line := Lines[i];
            Plain := True;
            for j := 1 to Length(Line) do
            begin
                Code := Ord(Line[j]);
                if (Code < 32) or (Code > 126) or (Code = 34) or (Code = 92) then
                begin
                    Plain := False;
                    Break;
                end;
            end;
            if not Plain then Lines[i] := JSONEscapeChars(Line);
        end;
        Result := StringReplace(Lines.Text, #13#10, '\n', REPLACEALL);
        // Lines.Text ends every line with a break; S may not have ended with one
        Last := Ord(S[Length(S)]);
        if (Last <> 10) and (Last <> 13) and (Length(Result) >= 2) then
            Result := Copy(Result, 1, Length(Result) - 2);
    finally
        Lines.Free;
    end;
end;

// Function to create a JSON name-value pair
function JSONPairStr(const Name, Value: String; IsString: Boolean): String;
begin
    if IsString then
        Result := '"' + JSONEscapeString(Name) + '": "' + JSONEscapeString(Value) + '"'
    else
        Result := '"' + JSONEscapeString(Name) + '": ' + Value;
end;

// Function to build a JSON object from a list of pairs
function BuildJSONObject(Pairs: TStringList; IndentLevel: Integer = 0): String;
var
    i: Integer;
    Output: TStringList;
    Indent, ChildIndent: String;
begin
    // Create indent strings based on level
    Indent := StringOfChar(' ', IndentLevel * 2);
    ChildIndent := StringOfChar(' ', (IndentLevel + 1) * 2);
    
    Output := TStringList.Create;
    try
        Output.Add(Indent + '{');
        
        for i := 0 to Pairs.Count - 1 do
        begin
            if i < Pairs.Count - 1 then
                Output.Add(ChildIndent + Pairs[i] + ',')
            else
                Output.Add(ChildIndent + Pairs[i]);
        end;
        
        Output.Add(Indent + '}');
        
        Result := Output.Text;
    finally
        Output.Free;
    end;
end;

// Function to build a JSON array from a list of items
function BuildJSONArray(Items: TStringList; ArrayName: String = ''; IndentLevel: Integer = 0): String;
var
    i: Integer;
    Output: TStringList;
    Indent, ChildIndent: String;
begin
    // Create indent strings based on level
    Indent := StringOfChar(' ', IndentLevel * 2);
    ChildIndent := StringOfChar(' ', (IndentLevel + 1) * 2);
    
    Output := TStringList.Create;
    try
        if ArrayName <> '' then
            Output.Add(Indent + '"' + JSONEscapeString(ArrayName) + '": [')
        else
            Output.Add(Indent + '[');
        
        for i := 0 to Items.Count - 1 do
        begin
            if i < Items.Count - 1 then
                Output.Add(ChildIndent + Items[i] + ',')
            else
                Output.Add(ChildIndent + Items[i]);
        end;
        
        Output.Add(Indent + ']');
        
        Result := Output.Text;
    finally
        Output.Free;
    end;
end;

// Return the JSON lines as one string. This used to save them to FileName
// and load them back, which changed nothing (WriteResponse saves the result
// the same way) but left temp_*.json copies of design data in the shared,
// world-readable exchange folder. Nothing reads those files; FileName is
// kept so the callers stay unchanged.
function WriteJSONToFile(JSON: TStringList; FileName: String = ''): String;
begin
    Result := JSON.Text;
end;

// Locale-safe StrToFloat: normalizes '.' to the system decimal separator before parsing.
// Mirrors AddJSONNumber which does the reverse on output (fwolter PR #3).
function SafeStrToFloat(S: String): Double;
begin
    S := StringReplace(S, '.', DecimalSeparator, REPLACEALL);
    Result := StrToFloat(S);
end;

// Helper function to add a simple property to a JSON object
procedure AddJSONProperty(List: TStringList; Name: String; Value: String; IsString: Boolean = True);
begin
    List.Add(JSONPairStr(Name, Value, IsString));
end;

// Helper to add a numeric property
procedure AddJSONNumber(List: TStringList; Name: String; Value: Double);
begin
    List.Add(JSONPairStr(Name, StringReplace(FloatToStr(Value), ',', '.', REPLACEALL), False));
end;

// Helper to add an integer property
procedure AddJSONInteger(List: TStringList; Name: String; Value: Integer);
begin
    List.Add(JSONPairStr(Name, IntToStr(Value), False));
end;

// Helper to add a boolean property
procedure AddJSONBoolean(List: TStringList; Name: String; Value: Boolean);
begin
    if Value then
        List.Add(JSONPairStr(Name, 'true', False))
    else
        List.Add(JSONPairStr(Name, 'false', False));
end;

// Decode JSON string escapes: \\ \" \/ \n \r \t and \uXXXX
function JSONUnescape(S: String): String;
var
    i : Integer;
    C : String;
begin
    Result := '';
    i := 1;
    while (i <= Length(S)) do
    begin
        C := Copy(S, i, 1);
        if (C = '\') and (i < Length(S)) then
        begin
            i := i + 1;
            C := Copy(S, i, 1);
            if (C = 'n') then
                Result := Result + #10
            else if (C = 'r') then
                Result := Result + #13
            else if (C = 't') then
                Result := Result + #9
            else if (C = 'u') and (i + 4 <= Length(S)) then
            begin
                Result := Result + Chr(StrToInt('$' + Copy(S, i + 1, 4)));
                i := i + 4;
            end
            else
                Result := Result + C;
        end
        else
            Result := Result + C;
        i := i + 1;
    end;
end;

// The string value of a '"key": "value",' request line: the trailing comma
// and surrounding quotes removed and JSON escapes decoded. Unlike TrimJSON
// it keeps commas and quotes inside the value, so file paths arrive intact.
function JSONLineValue(Line: String): String;
var
    S : String;
begin
    S := Trim(Copy(Line, Pos(':', Line) + 1, Length(Line)));
    if (Copy(S, Length(S), 1) = ',') then
        S := Trim(Copy(S, 1, Length(S) - 1));
    if (Length(S) >= 2) and (Copy(S, 1, 1) = '"') and (Copy(S, Length(S), 1) = '"') then
        S := Copy(S, 2, Length(S) - 2);
    Result := JSONUnescape(S);
end;

// Read the string array whose key is on RequestData[KeyLine] into List and
// return the index of the array's closing line, so the caller's scan goes on
// after it. The server writes '"key": [', one element per line and a line
// with just ']', or '"key": []' when the list is empty. Each element has its
// JSON escapes decoded, so backslashes (Altium's overbar notation), quotes,
// commas and brackets inside a value arrive exactly as sent.
function ReadJSONStringArray(RequestData: TStringList; KeyLine: Integer; List: TStringList): Integer;
var
    Line : String;
begin
    Result := KeyLine;
    if Pos('[]', RequestData[KeyLine]) > 0 then Exit;
    Result := KeyLine + 1;
    while Result < RequestData.Count do
    begin
        Line := Trim(RequestData[Result]);
        if (Line = ']') or (Line = '],') then Exit;
        if Copy(Line, Length(Line), 1) = ',' then
            Line := Copy(Line, 1, Length(Line) - 1);
        if (Length(Line) >= 2) and (Copy(Line, 1, 1) = '"') and (Copy(Line, Length(Line), 1) = '"') then
            Line := Copy(Line, 2, Length(Line) - 2);
        if Line <> '' then
            List.Add(JSONUnescape(Line));
        Result := Result + 1;
    end;
end;
