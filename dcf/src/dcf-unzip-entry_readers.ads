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

--  Entry_Readers: reading one entry of an archive a piece at a time, with
--  seeks, for Rose's zip archives (blancolioni/rose#1932, ADR 0074).
--
--  Extract inflates an entry from its start to its end in one call. An
--  Entry_Reader gives the entry's bytes as they are asked for, and seeks:
--
--  * Read fills a buffer and stops, and the next Read goes on from there.
--    The inflater's state (bit buffer, 32 KiB window, the block's Huffman
--    codes, a match half copied) is kept in the reader between calls.
--
--  * While it inflates, the reader takes a restart point each time its
--    output passes Restart_Interval bytes beyond the last one: the input
--    position to the bit, the window, the CRC-32 of the output so far, and
--    the block it is in. A point in the middle of a block also keeps where
--    the block's code description starts, which is decoded again when the
--    point is used, so points don't depend on how big blocks are.
--
--  * Seek goes on from where the reader is, or from the nearest restart
--    point before the target, whichever is nearer, and inflates forward
--    to the target. No seek inflates more than Restart_Interval bytes,
--    plus at most one match (258 bytes). A stored entry needs no points:
--    it seeks directly.
--
--  * The CRC-32 is checked when the end of the entry is reached, whatever
--    seeks came before: each restart point carries the CRC of the output
--    before it. For a stored entry, bytes that seeks skipped are read once
--    then. A mismatch makes that Read raise CRC_Error, and every later
--    Read and Seek raise it too.
--
--  * The points can be kept in a Restart_Table that outlives the reader,
--    and that every reader of the entry shares, so a point taken by one
--    reader bounds the seeks of the readers opened after it. A reader
--    opened without a table keeps its points to itself.
--
--  Several readers can share an archive's stream: a reader sets the
--  stream's index before each read of it.

with Ada.Streams;

with DCF.Streams;
with DCF.Zip;

private with Ada.Containers.Vectors;
private with Ada.Finalization;

package DCF.Unzip.Entry_Readers is
   pragma Preelaborate;

   use type Ada.Streams.Stream_Element_Offset;

   type Entry_Reader is tagged limited private;

   Default_Restart_Interval : constant := 2**20;  --  1 MiB

   subtype Offset_Type is DCF.Streams.Zs_Size_Type;
   --  A position in an entry's uncompressed bytes, from 0

   procedure Open
     (Reader           : in out Entry_Reader;
      Archive          :        DCF.Zip.Zip_Info;
      File             :        DCF.Zip.Archived_File;
      Restart_Interval :        Ada.Streams.Stream_Element_Count := Default_Restart_Interval)
   with Pre => Archive.Is_Loaded and Restart_Interval > 0;
   --  Open File, an entry of Archive, at its start. Raise
   --  Zip.Unsupported_Entry if the entry isn't Readable, Zip.Zip64_Archive
   --  if its local header is ZIP64, and Zip.Archive_Corrupted if the local
   --  header is damaged. Reader keeps an access to Archive's stream, which
   --  must outlive it. Reader's restart points are its own, and Close frees
   --  them.

   type Restart_Table is tagged limited private;
   --  The restart points of one entry, for every reader of it to share. A
   --  table holds points of one entry of one archive: give it to readers of
   --  that entry only, and Clear it if the archive's bytes change.

   function Interval (Table : Restart_Table) return Ada.Streams.Stream_Element_Count;
   --  How far apart its points are: Default_Restart_Interval unless set

   function Points (Table : Restart_Table) return Natural;
   --  How many points it holds

   procedure Set_Interval
     (Table    : in out Restart_Table;
      Interval :        Ada.Streams.Stream_Element_Count)
   with Pre => Interval > 0 and then Table.Points = 0;

   procedure Clear (Table : in out Restart_Table)
     with Post => Table.Points = 0;
   --  Free its points

   procedure Open
     (Reader  : in out Entry_Reader;
      Archive :        DCF.Zip.Zip_Info;
      File    :        DCF.Zip.Archived_File;
      Table   : not null access Restart_Table'Class)
   with Pre => Archive.Is_Loaded;
   --  Open File as the other Open does, with the restart points in Table,
   --  which must be File's table and outlive Reader. Reader uses the
   --  points already in Table and adds the ones it takes, and Close leaves
   --  them there.

   function Is_Open (Reader : Entry_Reader) return Boolean;

   function Size (Reader : Entry_Reader) return Offset_Type
     with Pre => Reader.Is_Open;
   --  The entry's uncompressed size

   function Position (Reader : Entry_Reader) return Offset_Type
     with Pre => Reader.Is_Open;
   --  Where the next Read starts

   procedure Read
     (Reader : in out Entry_Reader;
      Buffer :    out Ada.Streams.Stream_Element_Array;
      Last   :    out Ada.Streams.Stream_Element_Offset)
   with Pre => Reader.Is_Open;
   --  Read up to Buffer'Length bytes from Position. Last is Buffer'First - 1
   --  at the end of the entry. Raise CRC_Error from the Read that reaches the
   --  end if the CRC-32 doesn't match, Uncompressed_Size_Error if the data
   --  doesn't end where the entry's size says, and Zip.Archive_Corrupted if
   --  the data can't be inflated.

   procedure Seek (Reader : in out Entry_Reader; To : Offset_Type)
     with Pre => Reader.Is_Open and then To <= Reader.Size;
   --  Set Position to To

   procedure Close (Reader : in out Entry_Reader);
   --  Free the reader's restart points and buffers

   --  For tests

   function Restart_Points (Reader : Entry_Reader) return Natural;
   --  How many restart points the reader's table holds

   function Last_Seek_Inflated (Reader : Entry_Reader) return Offset_Type;
   --  How many bytes the last Seek inflated and discarded on its way to its
   --  target

private

   Window_Size : constant := 2**15;  --  32 KiB, deflate's distance limit

   type Window_Array is array (0 .. Window_Size - 1) of Ada.Streams.Stream_Element;

   --  Where the next input bit is: the index in the archive's stream of the
   --  next byte not yet in the bit buffer, and the bit buffer.

   type Input_Position is record
      Next_Byte : DCF.Streams.Zs_Index_Type := 1;
      Bits      : Unsigned_32 := 0;
      Count     : Natural := 0;
   end record;

   type Block_State is (Block_Header, Stored_Block, Coded_Block, Finished);

   --  A canonical Huffman code (RFC 1951, 3.2.2), decoded by a table of the
   --  first Fast_Bits bits for the short codes, and by counting for the
   --  rest, as zlib's puff does.

   Max_Bits  : constant := 15;
   Fast_Bits : constant := 9;

   type Count_Array is array (0 .. Max_Bits) of Natural;
   type Symbol_Array is array (0 .. 287) of Natural;

   type Fast_Entry is record
      Symbol : Natural := 0;
      Length : Natural := 0;  --  0: the code is longer than Fast_Bits
   end record;

   type Fast_Array is array (0 .. 2**Fast_Bits - 1) of Fast_Entry;

   type Huffman_Code is record
      Count  : Count_Array := (others => 0);
      Symbol : Symbol_Array := (others => 0);
      Fast   : Fast_Array;
   end record;

   type Restart_Point is record
      Output     : Offset_Type;
      Input      : Input_Position;
      Window     : Window_Array;
      CRC        : Unsigned_32;
      State      : Block_State;
      Last_Block : Boolean;
      Stored     : Natural;          --  Bytes left in a stored block
      Fixed      : Boolean;          --  A coded block's codes are fixed
      Codes_At   : Input_Position;   --  Where a dynamic block's codes are
   end record;

   type Restart_Point_Access is access Restart_Point;

   package Point_Vectors is
     new Ada.Containers.Vectors (Positive, Restart_Point_Access);

   type Restart_Table is new Ada.Finalization.Limited_Controlled with record
      Spacing : Offset_Type := Default_Restart_Interval;
      List    : Point_Vectors.Vector;   --  In order of Output
   end record;

   type Restart_Table_Access is access all Restart_Table'Class;

   overriding procedure Finalize (Table : in out Restart_Table);

   Input_Buffer_Size : constant := 2**14;

   type Entry_Reader is new Ada.Finalization.Limited_Controlled with record
      Opened       : Boolean := False;
      Archive      : DCF.Streams.Zipstream_Class_Access;
      Deflated     : Boolean := False;
      Data_First   : DCF.Streams.Zs_Index_Type := 1;
      Data_Size    : Offset_Type := 0;   --  Compressed size
      Entry_Size   : Offset_Type := 0;   --  Uncompressed size
      Expected_CRC : Unsigned_32 := 0;

      Output       : Offset_Type := 0;   --  Position
      CRC          : Unsigned_32 := 0;   --  Of the output before Output
      CRC_Upto     : Offset_Type := 0;   --  Stored: CRC covers 0 .. this - 1
      Checked      : Boolean := False;   --  The CRC has been checked
      Failure      : Natural := 0;       --  0, or the error every call raises

      --  Deflate's state

      State        : Block_State := Block_Header;
      Last_Block   : Boolean := False;
      Stored       : Natural := 0;
      Fixed        : Boolean := False;
      Codes_At     : Input_Position;
      Literals     : Huffman_Code;
      Distances    : Huffman_Code;
      Copy_Left    : Natural := 0;
      Copy_Back    : Natural := 0;
      Window       : Window_Array;

      --  Input

      Input        : Input_Position;
      Buffer       : Ada.Streams.Stream_Element_Array (1 .. Input_Buffer_Size);
      Buffer_First : DCF.Streams.Zs_Index_Type := 1;  --  Index of Buffer (1)
      Buffer_Last  : Ada.Streams.Stream_Element_Offset := 0;
      Overrun      : Natural := 0;   --  Bytes supplied past the data

      Own_Table    : aliased Restart_Table;
      Table        : Restart_Table_Access;   --  Own_Table or a shared one
      Seek_Cost    : Offset_Type := 0;
   end record;

   overriding procedure Finalize (Reader : in out Entry_Reader);

end DCF.Unzip.Entry_Readers;
