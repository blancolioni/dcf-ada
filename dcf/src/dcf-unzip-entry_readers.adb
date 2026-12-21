--  SPDX-License-Identifier: MIT
--
--  Copyright (c) 2026 the Rose authors
--
--  Permission is hereby granted, free of charge, to any person obtaining a copy
--  of this software and associated documentation files (the "Software"), to deal
--  in the Software without restriction, including without limitation the rights
--  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
--  copies of the Software, and to permit persons to whom the Software is
--  furnished to do so, subject to the following conditions:
--
--  The above copyright notice and this permission notice shall be included in
--  all copies or substantial portions of the Software.
--
--  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
--  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
--  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
--  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
--  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
--  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
--  THE SOFTWARE.

with Ada.IO_Exceptions;
with Ada.Unchecked_Deallocation;

with DCF.Zip.CRC;
with DCF.Zip.Headers;

package body DCF.Unzip.Entry_Readers is

   use Ada.Streams;

   procedure Free is
     new Ada.Unchecked_Deallocation (Restart_Point, Restart_Point_Access);

   --  The failures that stick: once one has happened, every Read and Seek
   --  raises it again.

   No_Failure       : constant := 0;
   CRC_Failure      : constant := 1;
   Size_Failure     : constant := 2;
   Corrupt_Failure  : constant := 3;

   procedure Raise_Failure (Reader : Entry_Reader)
     with No_Return;

   procedure Corrupt (Reader : in out Entry_Reader; Message : String)
     with No_Return;
   --  The data can't be inflated

   -------------------
   -- Raise_Failure --
   -------------------

   procedure Raise_Failure (Reader : Entry_Reader) is
   begin
      case Reader.Failure is
         when CRC_Failure =>
            raise CRC_Error with "CRC-32 doesn't match";
         when Size_Failure =>
            raise Uncompressed_Size_Error with "data doesn't end where the entry's size says";
         when others =>
            raise Zip.Archive_Corrupted with "entry's data is damaged";
      end case;
   end Raise_Failure;

   -------------
   -- Corrupt --
   -------------

   procedure Corrupt (Reader : in out Entry_Reader; Message : String) is
   begin
      Reader.Failure := Corrupt_Failure;
      raise Zip.Archive_Corrupted with Message;
   end Corrupt;

   ----------------------------------
   -- RFC 1951's tables, section 3.2.5 --
   ----------------------------------

   type Natural_Array is array (Natural range <>) of Natural;

   Length_Base : constant Natural_Array (0 .. 28) :=
     (3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
      35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258);

   Length_Extra : constant Natural_Array (0 .. 28) :=
     (0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
      3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0);

   Distance_Base : constant Natural_Array (0 .. 29) :=
     (1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
      257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
      8193, 12289, 16385, 24577);

   Distance_Extra : constant Natural_Array (0 .. 29) :=
     (0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
      7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13);

   Code_Length_Order : constant Natural_Array (0 .. 18) :=
     (16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15);

   -----------
   -- Input --
   -----------

   function Data_Last (Reader : Entry_Reader) return DCF.Streams.Zs_Index_Type is
     (Reader.Data_First + Reader.Data_Size - 1);

   Overrun_Limit : constant := 8;
   --  How many bytes of zeros past the end of the data a decoder may look
   --  ahead into before the data is taken to have ended early

   function Next_Byte (Reader : in out Entry_Reader) return Unsigned_32;
   --  The next byte of the data, or 0 a little way past its end

   procedure Need (Reader : in out Entry_Reader; N : Natural);
   --  At least N bits in the bit buffer

   procedure Dump (Reader : in out Entry_Reader; N : Natural);
   --  Drop N bits from the bit buffer

   function Take (Reader : in out Entry_Reader; N : Natural) return Natural;
   --  The next N bits, which are dropped

   procedure Set_Input (Reader : in out Entry_Reader; Position : Input_Position);

   ---------------
   -- Next_Byte --
   ---------------

   function Next_Byte (Reader : in out Entry_Reader) return Unsigned_32 is
      Index : constant DCF.Streams.Zs_Index_Type := Reader.Input.Next_Byte;
   begin
      Reader.Input.Next_Byte := Index + 1;

      if Index > Data_Last (Reader) then
         Reader.Overrun := Reader.Overrun + 1;
         if Reader.Overrun > Overrun_Limit then
            Corrupt (Reader, "compressed data ends early");
         end if;
         return 0;
      end if;

      if Index < Reader.Buffer_First
        or else Index >= Reader.Buffer_First + DCF.Streams.Zs_Size_Type (Reader.Buffer_Last)
      then
         declare
            Count : constant DCF.Streams.Zs_Size_Type :=
              DCF.Streams.Zs_Size_Type'Min (Input_Buffer_Size, Data_Last (Reader) - Index + 1);
         begin
            DCF.Streams.Set_Index (Reader.Archive.all, Index);
            Zip.Blockread
              (Reader.Archive.all,
               Reader.Buffer (1 .. Stream_Element_Offset (Count)));
            Reader.Buffer_First := Index;
            Reader.Buffer_Last := Stream_Element_Offset (Count);
         exception
            when Ada.IO_Exceptions.End_Error =>
               Corrupt (Reader, "archive ends inside an entry's data");
         end;
      end if;

      return Unsigned_32
        (Reader.Buffer (Stream_Element_Offset (Index - Reader.Buffer_First) + 1));
   end Next_Byte;

   ----------
   -- Need --
   ----------

   procedure Need (Reader : in out Entry_Reader; N : Natural) is
   begin
      while Reader.Input.Count < N loop
         declare
            Byte : constant Unsigned_32 := Next_Byte (Reader);
         begin
            Reader.Input.Bits :=
              Reader.Input.Bits or Shift_Left (Byte, Reader.Input.Count);
            Reader.Input.Count := Reader.Input.Count + 8;
         end;
      end loop;
   end Need;

   ----------
   -- Dump --
   ----------

   procedure Dump (Reader : in out Entry_Reader; N : Natural) is
   begin
      Reader.Input.Bits := Shift_Right (Reader.Input.Bits, N);
      Reader.Input.Count := Reader.Input.Count - N;
   end Dump;

   ----------
   -- Take --
   ----------

   function Take (Reader : in out Entry_Reader; N : Natural) return Natural is
      Value : Natural;
   begin
      if N = 0 then
         return 0;
      end if;
      Need (Reader, N);
      Value := Natural (Reader.Input.Bits and (Shift_Left (1, N) - 1));
      Dump (Reader, N);
      return Value;
   end Take;

   ---------------
   -- Set_Input --
   ---------------

   procedure Set_Input (Reader : in out Entry_Reader; Position : Input_Position) is
   begin
      Reader.Input := Position;
      Reader.Overrun :=
        (if Position.Next_Byte > Data_Last (Reader)
         then Natural (Position.Next_Byte - Data_Last (Reader) - 1)
         else 0);
   end Set_Input;

   -------------
   -- Huffman --
   -------------

   procedure Build
     (Reader  : in out Entry_Reader;
      Code    :    out Huffman_Code;
      Lengths :        Natural_Array;
      Left    :    out Integer);
   --  Make Code from the code lengths of its symbols, Lengths (Lengths'First)
   --  being symbol 0's. Left is 0 for a complete code and more for one that
   --  is incomplete. An over-subscribed code is corrupt.

   function Decode
     (Reader : in out Entry_Reader;
      Code   :        Huffman_Code) return Natural;
   --  The next symbol in Code

   -----------
   -- Build --
   -----------

   procedure Build
     (Reader  : in out Entry_Reader;
      Code    :    out Huffman_Code;
      Lengths :        Natural_Array;
      Left    :    out Integer)
   is
      Offsets   : Count_Array := (others => 0);
      Next_Code : Count_Array := (others => 0);
   begin
      Code.Count := (others => 0);
      Code.Symbol := (others => 0);
      Code.Fast := (others => (Symbol => 0, Length => 0));

      for Length of Lengths loop
         Code.Count (Length) := Code.Count (Length) + 1;
      end loop;

      Left := 1;
      if Code.Count (0) = Lengths'Length then
         Left := 0;   --  No codes: complete, but nothing decodes
         return;
      end if;

      for Length in 1 .. Max_Bits loop
         Left := Left * 2 - Code.Count (Length);
         if Left < 0 then
            Corrupt (Reader, "over-subscribed Huffman code");
         end if;
      end loop;

      for Length in 1 .. Max_Bits - 1 loop
         Offsets (Length + 1) := Offsets (Length) + Code.Count (Length);
      end loop;

      for Symbol in Lengths'Range loop
         if Lengths (Symbol) /= 0 then
            Code.Symbol (Offsets (Lengths (Symbol))) := Symbol - Lengths'First;
            Offsets (Lengths (Symbol)) := Offsets (Lengths (Symbol)) + 1;
         end if;
      end loop;

      --  The table of the first Fast_Bits bits: each code of at most
      --  Fast_Bits bits fills every entry that starts with it. Codes are
      --  packed starting with their first bit (RFC 1951, 3.1.1), so the
      --  table is indexed by the code's bits reversed.

      declare
         Value : Natural := 0;
      begin
         for Length in 1 .. Max_Bits loop
            Value := (Value + (if Length = 1 then 0 else Code.Count (Length - 1))) * 2;
            Next_Code (Length) := Value;
         end loop;
      end;

      for Symbol in Lengths'Range loop
         declare
            Length : constant Natural := Lengths (Symbol);
         begin
            if Length in 1 .. Fast_Bits then
               declare
                  Value    : constant Natural := Next_Code (Length);
                  Reversed : Natural := 0;
                  Index    : Natural;
               begin
                  Next_Code (Length) := Value + 1;
                  for Bit in 0 .. Length - 1 loop
                     if (Value / 2**Bit) mod 2 = 1 then
                        Reversed := Reversed + 2**(Length - 1 - Bit);
                     end if;
                  end loop;
                  Index := Reversed;
                  while Index < 2**Fast_Bits loop
                     Code.Fast (Index) := (Symbol => Symbol - Lengths'First, Length => Length);
                     Index := Index + 2**Length;
                  end loop;
               end;
            elsif Length > Fast_Bits then
               Next_Code (Length) := Next_Code (Length) + 1;
            end if;
         end;
      end loop;
   end Build;

   ------------
   -- Decode --
   ------------

   function Decode
     (Reader : in out Entry_Reader;
      Code   :        Huffman_Code) return Natural
   is
   begin
      Need (Reader, Max_Bits);

      declare
         Fast : constant Fast_Entry :=
           Code.Fast (Natural (Reader.Input.Bits and (2**Fast_Bits - 1)));
      begin
         if Fast.Length > 0 then
            Dump (Reader, Fast.Length);
            return Fast.Symbol;
         end if;
      end;

      --  Longer than Fast_Bits: count through the code lengths (puff.c)

      declare
         Bits  : Unsigned_32 := Reader.Input.Bits;
         Value : Integer := 0;
         First : Integer := 0;
         Index : Integer := 0;
         Count : Integer;
      begin
         for Length in 1 .. Max_Bits loop
            Value := Value + Integer (Bits and 1);
            Bits := Shift_Right (Bits, 1);
            Count := Code.Count (Length);
            if Value - Count < First then
               Dump (Reader, Length);
               return Code.Symbol (Index + (Value - First));
            end if;
            Index := Index + Count;
            First := (First + Count) * 2;
            Value := Value * 2;
         end loop;
      end;

      Corrupt (Reader, "invalid Huffman code");
   end Decode;

   ---------------------
   -- Blocks' codes --
   ---------------------

   procedure Build_Fixed_Codes (Reader : in out Entry_Reader);
   --  RFC 1951, 3.2.6

   procedure Read_Dynamic_Codes (Reader : in out Entry_Reader);
   --  RFC 1951, 3.2.7, from the input position

   -----------------------
   -- Build_Fixed_Codes --
   -----------------------

   procedure Build_Fixed_Codes (Reader : in out Entry_Reader) is
      Left : Integer;
   begin
      Build (Reader, Reader.Literals,
             (0 .. 143 => 8, 144 .. 255 => 9, 256 .. 279 => 7, 280 .. 287 => 8),
             Left);
      Build (Reader, Reader.Distances, (0 .. 29 => 5), Left);
   end Build_Fixed_Codes;

   ------------------------
   -- Read_Dynamic_Codes --
   ------------------------

   procedure Read_Dynamic_Codes (Reader : in out Entry_Reader) is
      Literal_Count  : constant Natural := 257 + Take (Reader, 5);
      Distance_Count : constant Natural := 1 + Take (Reader, 5);
      Length_Count   : constant Natural := 4 + Take (Reader, 4);
      Left           : Integer;
   begin
      if Literal_Count > 286 or else Distance_Count > 30 then
         Corrupt (Reader, "too many Huffman codes in a block");
      end if;

      declare
         Code_Lengths : Natural_Array (0 .. 18) := (others => 0);
         Length_Code  : Huffman_Code;
         Lengths      : Natural_Array (0 .. Literal_Count + Distance_Count - 1) :=
           (others => 0);
         Index        : Natural := 0;
      begin
         for J in 0 .. Length_Count - 1 loop
            Code_Lengths (Code_Length_Order (J)) := Take (Reader, 3);
         end loop;

         Build (Reader, Length_Code, Code_Lengths, Left);
         if Left /= 0 then
            Corrupt (Reader, "incomplete code length code");
         end if;

         while Index < Lengths'Length loop
            declare
               Symbol : constant Natural := Decode (Reader, Length_Code);
               Value  : Natural := 0;
               Repeat : Natural;
            begin
               if Symbol < 16 then
                  Lengths (Index) := Symbol;
                  Index := Index + 1;
               else
                  case Symbol is
                     when 16 =>
                        if Index = 0 then
                           Corrupt (Reader, "repeat of no code length");
                        end if;
                        Value := Lengths (Index - 1);
                        Repeat := 3 + Take (Reader, 2);
                     when 17 =>
                        Repeat := 3 + Take (Reader, 3);
                     when others =>
                        Repeat := 11 + Take (Reader, 7);
                  end case;
                  if Index + Repeat > Lengths'Length then
                     Corrupt (Reader, "too many code lengths");
                  end if;
                  Lengths (Index .. Index + Repeat - 1) := (others => Value);
                  Index := Index + Repeat;
               end if;
            end;
         end loop;

         if Lengths (256) = 0 then
            Corrupt (Reader, "no end-of-block code");
         end if;

         --  An incomplete code is allowed only if it is a single code of
         --  one bit (puff.c, RFC 1951 3.2.7).

         Build (Reader, Reader.Literals, Lengths (0 .. Literal_Count - 1), Left);
         if Left > 0
           and then Literal_Count /= Reader.Literals.Count (0) + Reader.Literals.Count (1)
         then
            Corrupt (Reader, "incomplete literal/length code");
         end if;

         Build (Reader, Reader.Distances,
                Lengths (Literal_Count .. Lengths'Last), Left);
         if Left > 0
           and then Distance_Count /= Reader.Distances.Count (0) + Reader.Distances.Count (1)
         then
            Corrupt (Reader, "incomplete distance code");
         end if;
      end;
   end Read_Dynamic_Codes;

   -----------
   -- Reset --
   -----------

   procedure Reset (Reader : in out Entry_Reader);
   --  Back to the start of the entry

   procedure Reset (Reader : in out Entry_Reader) is
   begin
      Reader.Output := 0;
      Zip.CRC.Init (Reader.CRC);
      Reader.State := Block_Header;
      Reader.Last_Block := False;
      Reader.Stored := 0;
      Reader.Copy_Left := 0;
      Set_Input (Reader, (Next_Byte => Reader.Data_First, Bits => 0, Count => 0));
   end Reset;

   -------------
   -- Restore --
   -------------

   procedure Restore (Reader : in out Entry_Reader; Point : Restart_Point);

   procedure Restore (Reader : in out Entry_Reader; Point : Restart_Point) is
   begin
      Reader.Output := Point.Output;
      Reader.Window := Point.Window;
      Reader.CRC := Point.CRC;
      Reader.State := Point.State;
      Reader.Last_Block := Point.Last_Block;
      Reader.Stored := Point.Stored;
      Reader.Fixed := Point.Fixed;
      Reader.Codes_At := Point.Codes_At;
      Reader.Copy_Left := 0;

      if Point.State = Coded_Block then
         if Point.Fixed then
            Build_Fixed_Codes (Reader);
         else
            Set_Input (Reader, Point.Codes_At);
            Read_Dynamic_Codes (Reader);
         end if;
      end if;

      Set_Input (Reader, Point.Input);
   end Restore;

   ----------
   -- Open --
   ----------

   --------------
   -- Interval --
   --------------

   function Interval (Table : Restart_Table) return Stream_Element_Count is
     (Stream_Element_Count (Table.Spacing));

   ------------
   -- Points --
   ------------

   function Points (Table : Restart_Table) return Natural is
     (Natural (Table.List.Length));

   ------------------
   -- Set_Interval --
   ------------------

   procedure Set_Interval
     (Table    : in out Restart_Table;
      Interval :        Stream_Element_Count)
   is
   begin
      Table.Spacing := Offset_Type (Interval);
   end Set_Interval;

   -----------
   -- Clear --
   -----------

   procedure Clear (Table : in out Restart_Table) is
   begin
      for Point of Table.List loop
         Free (Point);
      end loop;
      Table.List.Clear;
   end Clear;

   --------------
   -- Finalize --
   --------------

   overriding procedure Finalize (Table : in out Restart_Table) is
   begin
      Clear (Table);
   end Finalize;

   ----------
   -- Open --
   ----------

   procedure Open
     (Reader           : in out Entry_Reader;
      Archive          :        DCF.Zip.Zip_Info;
      File             :        DCF.Zip.Archived_File;
      Restart_Interval :        Ada.Streams.Stream_Element_Count := Default_Restart_Interval)
   is
   begin
      Close (Reader);
      Set_Interval (Reader.Own_Table, Restart_Interval);
      Open (Reader, Archive, File, Reader.Own_Table'Unchecked_Access);
   end Open;

   procedure Open
     (Reader  : in out Entry_Reader;
      Archive :        DCF.Zip.Zip_Info;
      File    :        DCF.Zip.Archived_File;
      Table   : not null access Restart_Table'Class)
   is
      Local : Zip.Headers.Local_File_Header;
      Data  : DCF.Streams.Zs_Index_Type;
   begin
      if Restart_Table_Access (Table) /= Reader.Own_Table'Unchecked_Access then
         Close (Reader);
      end if;
      Reader.Table := Restart_Table_Access (Table);

      if not File.Readable then
         raise Zip.Unsupported_Entry with File.Name & ": " & File.Unreadable_Reason;
      end if;

      begin
         Zip.Headers.Read_Local_Header
           (Archive.Stream.all, File.File_Index, Local, Data);
      exception
         when Zip.Headers.Bad_Local_Header | Ada.IO_Exceptions.End_Error =>
            raise Zip.Archive_Corrupted with File.Name & ": bad local header";
      end;

      Reader.Archive := Archive.Stream;
      Reader.Deflated := File.Compressed;
      Reader.Data_First := Data;
      Reader.Data_Size := Offset_Type (File.Compressed_Size);
      Reader.Entry_Size := Offset_Type (File.Uncompressed_Size);
      Reader.Expected_CRC := File.CRC_32;
      Reader.CRC_Upto := 0;
      Reader.Checked := False;
      Reader.Failure := No_Failure;
      Reader.Buffer_First := 1;
      Reader.Buffer_Last := 0;
      Reader.Seek_Cost := 0;
      Reset (Reader);
      Reader.Opened := True;
   end Open;

   -------------
   -- Is_Open --
   -------------

   function Is_Open (Reader : Entry_Reader) return Boolean is (Reader.Opened);

   ----------
   -- Size --
   ----------

   function Size (Reader : Entry_Reader) return Offset_Type is (Reader.Entry_Size);

   --------------
   -- Position --
   --------------

   function Position (Reader : Entry_Reader) return Offset_Type is (Reader.Output);

   --------------------
   -- Restart_Points --
   --------------------

   function Restart_Points (Reader : Entry_Reader) return Natural is
     (if Reader.Table = null then 0 else Reader.Table.Points);

   ------------------------
   -- Last_Seek_Inflated --
   ------------------------

   function Last_Seek_Inflated (Reader : Entry_Reader) return Offset_Type is
     (Reader.Seek_Cost);

   -----------------
   -- Read_Stored --
   -----------------

   procedure Read_Stored
     (Reader : in out Entry_Reader;
      Buffer :    out Stream_Element_Array;
      Last   :    out Stream_Element_Offset);
   --  Read from an entry that is stored. The CRC covers the bytes from the
   --  start up to CRC_Upto; bytes that seeks skipped are read when the end
   --  is reached.

   procedure Read_Stored
     (Reader : in out Entry_Reader;
      Buffer :    out Stream_Element_Array;
      Last   :    out Stream_Element_Offset)
   is
      procedure Check;
      --  The whole entry has been read: finish the CRC and check it

      procedure Check is
         Scratch : Stream_Element_Array (1 .. Input_Buffer_Size);
      begin
         while Reader.CRC_Upto < Reader.Entry_Size loop
            declare
               Count : constant Offset_Type :=
                 Offset_Type'Min (Scratch'Length, Reader.Entry_Size - Reader.CRC_Upto);
            begin
               DCF.Streams.Set_Index
                 (Reader.Archive.all, Reader.Data_First + Reader.CRC_Upto);
               Zip.Blockread
                 (Reader.Archive.all, Scratch (1 .. Stream_Element_Offset (Count)));
               Zip.CRC.Update_Stream_Array
                 (Reader.CRC, Scratch (1 .. Stream_Element_Offset (Count)));
               Reader.CRC_Upto := Reader.CRC_Upto + Count;
            end;
         end loop;

         Reader.Checked := True;
         if Zip.CRC.Final (Reader.CRC) /= Reader.Expected_CRC then
            Reader.Failure := CRC_Failure;
            Raise_Failure (Reader);
         end if;
      end Check;

      Count : constant Offset_Type :=
        Offset_Type'Min (Buffer'Length, Reader.Entry_Size - Reader.Output);
   begin
      Last := Buffer'First + Stream_Element_Offset (Count) - 1;

      if Count > 0 then
         DCF.Streams.Set_Index (Reader.Archive.all, Reader.Data_First + Reader.Output);
         Zip.Blockread (Reader.Archive.all, Buffer (Buffer'First .. Last));

         if Reader.Output <= Reader.CRC_Upto
           and then Reader.CRC_Upto < Reader.Output + Count
         then
            Zip.CRC.Update_Stream_Array
              (Reader.CRC,
               Buffer (Buffer'First + Stream_Element_Offset (Reader.CRC_Upto - Reader.Output)
                       .. Last));
            Reader.CRC_Upto := Reader.Output + Count;
         end if;

         Reader.Output := Reader.Output + Count;
      end if;

      if Reader.Output = Reader.Entry_Size and then not Reader.Checked then
         Check;
      end if;
   exception
      when Ada.IO_Exceptions.End_Error =>
         Corrupt (Reader, "archive ends inside an entry's data");
   end Read_Stored;

   -------------------
   -- Read_Deflated --
   -------------------

   procedure Read_Deflated
     (Reader : in out Entry_Reader;
      Buffer :    out Stream_Element_Array;
      Last   :    out Stream_Element_Offset);

   procedure Read_Deflated
     (Reader : in out Entry_Reader;
      Buffer :    out Stream_Element_Array;
      Last   :    out Stream_Element_Offset)
   is
      Next     : Stream_Element_Offset := Buffer'First;
      CRC_From : Stream_Element_Offset := Buffer'First;
      --  The output from CRC_From to Next - 1 isn't in the CRC yet

      procedure Put (Byte : Stream_Element);
      pragma Inline (Put);

      procedure Update_CRC;
      --  Bring the CRC up to the output

      procedure Take_Point;
      --  Take a restart point here

      procedure Finish;
      --  The last block has ended: check the size and the CRC

      ---------
      -- Put --
      ---------

      procedure Put (Byte : Stream_Element) is
      begin
         Reader.Window (Natural (Reader.Output mod Window_Size)) := Byte;
         Buffer (Next) := Byte;
         Next := Next + 1;
         Reader.Output := Reader.Output + 1;
      end Put;

      ----------------
      -- Update_CRC --
      ----------------

      procedure Update_CRC is
      begin
         if CRC_From < Next then
            Zip.CRC.Update_Stream_Array (Reader.CRC, Buffer (CRC_From .. Next - 1));
            CRC_From := Next;
         end if;
      end Update_CRC;

      ----------------
      -- Take_Point --
      ----------------

      procedure Take_Point is
      begin
         Update_CRC;
         Reader.Table.List.Append
           (new Restart_Point'
              (Output     => Reader.Output,
               Input      => Reader.Input,
               Window     => Reader.Window,
               CRC        => Reader.CRC,
               State      => Reader.State,
               Last_Block => Reader.Last_Block,
               Stored     => Reader.Stored,
               Fixed      => Reader.Fixed,
               Codes_At   => Reader.Codes_At));
      end Take_Point;

      ------------
      -- Finish --
      ------------

      procedure Finish is
      begin
         Update_CRC;
         Reader.State := Finished;
         Reader.Checked := True;
         if Reader.Output /= Reader.Entry_Size then
            Reader.Failure := Size_Failure;
            Raise_Failure (Reader);
         elsif Zip.CRC.Final (Reader.CRC) /= Reader.Expected_CRC then
            Reader.Failure := CRC_Failure;
            Raise_Failure (Reader);
         end if;
      end Finish;

   begin
      loop
         --  The rest of a match

         while Reader.Copy_Left > 0 and then Next <= Buffer'Last loop
            Put (Reader.Window
                   (Natural ((Reader.Output - Offset_Type (Reader.Copy_Back)) mod Window_Size)));
            Reader.Copy_Left := Reader.Copy_Left - 1;
         end loop;

         exit when Next > Buffer'Last or else Reader.State = Finished;

         if Reader.Output > Reader.Entry_Size then
            Reader.Failure := Size_Failure;
            Raise_Failure (Reader);
         end if;

         --  A restart point, once the output has gone the interval past the
         --  table's last point. A reader behind the last point, perhaps
         --  because another reader took it, takes none.

         if Reader.Output > 0
           and then Reader.Output >=
             (if Reader.Table.List.Is_Empty then Reader.Table.Spacing
              else Reader.Table.List.Last_Element.Output + Reader.Table.Spacing)
         then
            Take_Point;
         end if;

         case Reader.State is
            when Finished =>
               null;

            when Block_Header =>
               if Reader.Last_Block then
                  Finish;
               else
                  Reader.Last_Block := Take (Reader, 1) = 1;
                  case Take (Reader, 2) is
                     when 0 =>
                        Dump (Reader, Reader.Input.Count mod 8);
                        declare
                           Length     : constant Natural := Take (Reader, 16);
                           Complement : constant Natural := Take (Reader, 16);
                        begin
                           if Length + Complement /= 16#FFFF# then
                              Corrupt (Reader, "stored block's length is damaged");
                           end if;
                           Reader.Stored := Length;
                           Reader.State := Stored_Block;
                        end;
                     when 1 =>
                        Build_Fixed_Codes (Reader);
                        Reader.Fixed := True;
                        Reader.State := Coded_Block;
                     when 2 =>
                        Reader.Codes_At := Reader.Input;
                        Read_Dynamic_Codes (Reader);
                        Reader.Fixed := False;
                        Reader.State := Coded_Block;
                     when others =>
                        Corrupt (Reader, "invalid block type");
                  end case;
               end if;

            when Stored_Block =>
               if Reader.Stored = 0 then
                  Reader.State := Block_Header;
               else
                  Put (Stream_Element (Take (Reader, 8)));
                  Reader.Stored := Reader.Stored - 1;
               end if;

            when Coded_Block =>
               declare
                  Symbol : constant Natural := Decode (Reader, Reader.Literals);
               begin
                  if Symbol < 256 then
                     Put (Stream_Element (Symbol));
                  elsif Symbol = 256 then
                     Reader.State := Block_Header;
                  elsif Symbol - 257 > Length_Base'Last then
                     Corrupt (Reader, "invalid length code");
                  else
                     declare
                        Length   : constant Natural :=
                          Length_Base (Symbol - 257) + Take (Reader, Length_Extra (Symbol - 257));
                        Code     : constant Natural := Decode (Reader, Reader.Distances);
                        Distance : Natural;
                     begin
                        if Code > Distance_Base'Last then
                           Corrupt (Reader, "invalid distance code");
                        end if;
                        Distance := Distance_Base (Code) + Take (Reader, Distance_Extra (Code));
                        if Offset_Type (Distance) > Reader.Output then
                           Corrupt (Reader, "distance too far back");
                        end if;
                        Reader.Copy_Left := Length;
                        Reader.Copy_Back := Distance;
                     end;
                  end if;
               end;
         end case;
      end loop;

      Update_CRC;
      Last := Next - 1;
   end Read_Deflated;

   ----------
   -- Read --
   ----------

   procedure Read
     (Reader : in out Entry_Reader;
      Buffer :    out Ada.Streams.Stream_Element_Array;
      Last   :    out Ada.Streams.Stream_Element_Offset)
   is
   begin
      if Reader.Failure /= No_Failure then
         Raise_Failure (Reader);
      end if;

      if Reader.Deflated then
         Read_Deflated (Reader, Buffer, Last);
      else
         Read_Stored (Reader, Buffer, Last);
      end if;
   end Read;

   ----------
   -- Seek --
   ----------

   procedure Seek (Reader : in out Entry_Reader; To : Offset_Type) is
      Best : Restart_Point_Access;
   begin
      if Reader.Failure /= No_Failure then
         Raise_Failure (Reader);
      end if;

      Reader.Seek_Cost := 0;

      if not Reader.Deflated then
         Reader.Output := To;
         return;
      end if;

      if To = Reader.Output then
         return;
      end if;

      for Point of Reader.Table.List loop
         exit when Point.Output > To;
         Best := Point;
      end loop;

      if To > Reader.Output
        and then (Best = null or else Best.Output <= Reader.Output)
      then
         null;    --  Nearer from here
      elsif Best /= null then
         Restore (Reader, Best.all);
      else
         Reset (Reader);
      end if;

      declare
         Scratch : Stream_Element_Array (1 .. Window_Size);
         Last    : Stream_Element_Offset;
      begin
         while Reader.Output < To loop
            Read
              (Reader,
               Scratch (1 .. Stream_Element_Offset
                         (Offset_Type'Min (Scratch'Length, To - Reader.Output))),
               Last);
            if Last < Scratch'First then
               Corrupt (Reader, "data ends before the entry's size");
            end if;
            Reader.Seek_Cost := Reader.Seek_Cost + Offset_Type (Last);
         end loop;
      end;
   end Seek;

   -----------
   -- Close --
   -----------

   procedure Close (Reader : in out Entry_Reader) is
   begin
      Clear (Reader.Own_Table);
      Reader.Table := null;
      Reader.Opened := False;
   end Close;

   --------------
   -- Finalize --
   --------------

   overriding procedure Finalize (Reader : in out Entry_Reader) is
   begin
      Close (Reader);
   end Finalize;

end DCF.Unzip.Entry_Readers;
