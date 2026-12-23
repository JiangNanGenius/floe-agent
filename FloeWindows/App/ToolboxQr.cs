// SPDX-License-Identifier: MPL-2.0
using System.Text;
using SkiaSharp;

namespace Floe.Windows;

// QR Model 2, byte mode, versions 1–10. UTF-8 ECI is explicit for non-ASCII.
// Keep symbol construction bounded. A four-module quiet zone is part of the PNG.
internal static class ToolboxQr
{
    internal static readonly string[] Levels = ["L", "M", "Q", "H"];
    private static readonly int[][] Parity =
    [
        [7,10,15,20,26,18,20,24,30,18], [10,16,26,18,24,16,18,22,22,26],
        [13,22,18,26,18,24,18,22,20,24], [17,28,22,16,22,28,26,26,24,28]
    ];
    private static readonly int[][] Blocks =
    [
        [1,1,1,1,1,2,2,2,2,4], [1,1,1,2,2,4,4,4,5,5],
        [1,1,2,2,4,4,6,6,8,8], [1,1,2,4,4,4,5,6,8,8]
    ];

    internal static byte[] Generate(string text, int level, int scale, CancellationToken token)
    {
        if (string.IsNullOrEmpty(text)) throw new ToolboxError("请输入内容。", "Enter text.");
        if (level is < 0 or > 3 || scale is < 2 or > 16 || text.Length > 271) throw ToolboxError.Limit();
        var data = new UTF8Encoding(false, true).GetBytes(text);
        bool eci = data.Length != text.Length;
        for (int v = 1; v <= 10; v++)
        {
            token.ThrowIfCancellationRequested();
            var symbol = new Matrix(v, level);
            int n = Blocks[level][v - 1], ecc = Parity[level][v - 1];
            int capacity = symbol.DataBits / 8 - n * ecc;
            int countBits = v < 10 ? 8 : 16;
            if ((eci ? 12 : 0) + 4 + countBits + data.Length * 8 > capacity * 8) continue;
            var words = new byte[capacity];
            int position = 0;
            void Put(int number, int width)
            {
                for (int bit = width - 1; bit >= 0; bit--, position++)
                    words[position / 8] |= (byte)(((number >> bit) & 1) << (7 - position % 8));
            }
            if (eci) { Put(7, 4); Put(26, 8); }
            Put(4, 4); Put(data.Length, countBits);
            foreach (byte b in data) Put(b, 8);
            int firstPad = (position + 4 + 7) / 8;
            for (int i = firstPad; i < capacity; i++) words[i] = (byte)((i - firstPad) % 2 == 0 ? 236 : 17);
            return symbol.Render(Interleave(words, n, ecc), scale, token);
        }
        throw ToolboxError.Limit();
    }

    private static byte Product(int a, int b)
    {
        int result = 0;
        for (; b > 0; b >>= 1)
        {
            if ((b & 1) != 0) result ^= a;
            a <<= 1;
            if (a >= 256) a ^= 0x11D;
        }
        return (byte)result;
    }

    private static byte[] Interleave(byte[] input, int blocks, int ecc)
    {
        var polynomial = new byte[ecc + 1];
        polynomial[0] = 1;
        byte root = 1;
        for (int i = 1; i <= ecc; i++)
        {
            for (int j = i; j > 0; j--) polynomial[j] ^= Product(polynomial[j - 1], root);
            root = Product(root, 2);
        }
        int firstLong = blocks - input.Length % blocks;
        var rows = new List<(byte[] Message, byte[] Check)>();
        int start = 0;
        for (int i = 0; i < blocks; i++)
        {
            int length = input.Length / blocks + (i >= firstLong ? 1 : 0);
            byte[] row = input[start..(start + length)];
            start += length;
            var work = new byte[length + ecc];
            row.CopyTo(work, 0);
            for (int j = 0; j < length; j++)
                for (int k = 1; k <= ecc; k++) work[j + k] ^= Product(work[j], polynomial[k]);
            rows.Add((row, work[length..]));
        }
        var result = new List<byte>(input.Length + blocks * ecc);
        for (int column = 0; column < rows[^1].Message.Length; column++)
            foreach (var row in rows)
                if (column < row.Message.Length) result.Add(row.Message[column]);
        for (int column = 0; column < ecc; column++)
            foreach (var row in rows) result.Add(row.Check[column]);
        return result.ToArray();
    }

    private sealed class Matrix
    {
        private readonly int side, level;
        private readonly bool[,] fixedCell, dark;
        internal int DataBits { get; private set; }

        private void Mark(int x, int y, bool color)
        {
            if (x < 0 || y < 0 || x >= side || y >= side) return;
            fixedCell[x, y] = true;
            dark[x, y] = color;
        }
        private void Target(int x, int y, int radius)
        {
            for (int a = -radius; a <= radius; a++)
                for (int b = -radius; b <= radius; b++)
                {
                    int d = Math.Max(Math.Abs(a), Math.Abs(b));
                    Mark(x + a, y + b, radius == 4 ? d is not (2 or 4) : d != 1);
                }
        }

        internal Matrix(int version, int correction)
        {
            level = correction;
            side = 17 + 4 * version;
            dark = new bool[side, side]; fixedCell = new bool[side, side];
            for (int i = 0; i < side; i++)
            {
                Mark(6, i, i % 2 == 0);
                Mark(i, 6, i % 2 == 0);
            }
            Target(3, 3, 4); Target(3, side - 4, 4); Target(side - 4, 3, 4);
            int[] points = version switch { 1 => [], < 7 => [6, side - 7], _ => [6, side / 2, side - 7] };
            foreach (int x in points)
                foreach (int y in points)
                    if (!(x == 6 && (y == 6 || y == side - 7) || x == side - 7 && y == 6)) Target(x, y, 2);
            if (version >= 7)
            {
                int bits = WithCheck(version, 12, 0x1F25);
                for (int i = 0; i < 18; i++)
                {
                    int col = side - 11 + i % 3, row = i / 3;
                    Mark(col, row, (bits >> i & 1) != 0);
                    Mark(row, col, (bits >> i & 1) != 0);
                }
            }
            Format(0);
            foreach (bool used in fixedCell) if (!used) DataBits++;
        }

        private static int WithCheck(int data, int width, int generator)
        {
            int remainder = data;
            for (int i = 0; i < width; i++)
                remainder = (remainder << 1) ^ ((remainder >> (width - 1)) != 0 ? generator : 0);
            return data << width | remainder;
        }

        private void Format(int mask)
        {
            int data = ((level ^ 1) << 3) | mask;
            int bits = WithCheck(data, 10, 0x537) ^ 0x5412;
            for (int i = 0; i < 15; i++)
            {
                bool bit = ((bits >> i) & 1) != 0;
                if (i < 8) Mark(8, i < 6 ? i : i + 1, bit);
                else Mark(i == 8 ? 7 : 14 - i, 8, bit);
                if (i < 8) Mark(side - 1 - i, 8, bit);
                else Mark(8, side + i - 15, bit);
            }
            Mark(8, side - 8, true);
        }

        private void Fill(byte[] bytes, int mask)
        {
            Format(mask);
            int bit = 0;
            bool up = true;
            for (int right = side - 1; right >= 1; right -= 2)
            {
                if (right == 6) right--;
                for (int row = 0; row < side; row++)
                    for (int x = right; x >= right - 1; x--)
                    {
                        int y = up ? side - 1 - row : row;
                        if (fixedCell[x, y]) continue;
                        bool value = bit < bytes.Length * 8 && (bytes[bit / 8] >> (7 - bit % 8) & 1) != 0;
                        int xy = x * y;
                        bool invert = mask switch
                        {
                            0 => (x + y) % 2 == 0, 1 => y % 2 == 0, 2 => x % 3 == 0, 3 => (x + y) % 3 == 0,
                            4 => (y / 2 + x / 3) % 2 == 0, 5 => xy % 2 + xy % 3 == 0,
                            6 => (xy % 2 + xy % 3) % 2 == 0, _ => ((x + y) % 2 + xy % 3) % 2 == 0
                        };
                        dark[x,y] = value ^ invert;
                        bit++;
                    }
                up = !up;
            }
        }

        private int Penalty()
        {
            int penalty = 0, sum = 0;
            for (int line = 0; line < side; line++)
            {
                for (int axis = 0; axis < 2; axis++)
                {
                    bool previous = false;
                    int run = 0, pattern = 0;
                    for (int j = 0; j < side; j++)
                    {
                        bool cell = axis == 0 ? dark[line,j] : dark[j,line];
                        run = cell == previous ? run + 1 : 1;
                        previous = cell;
                        if (run >= 5) penalty += run == 5 ? 3 : 1;
                        pattern = (pattern << 1 | (cell ? 1 : 0)) & 2047;
                        if (j >= 10 && pattern is 0x05D or 0x5D0) penalty += 40;
                        if (axis != 0) continue;
                        if (cell) sum++;
                        if (line > 0 && j > 0 && cell == dark[line - 1,j] &&
                            cell == dark[line,j - 1] && cell == dark[line - 1,j - 1]) penalty += 3;
                    }
                }
            }
            return penalty + Math.Abs(sum * 20 - side * side * 10) / (side * side) * 10;
        }

        internal byte[] Render(byte[] bytes, int scale, CancellationToken token)
        {
            int best = 0, minimum = int.MaxValue;
            for (int mask = 0; mask < 8; mask++)
            {
                token.ThrowIfCancellationRequested();
                Fill(bytes, mask);
                int score = Penalty();
                if (score < minimum) { best = mask; minimum = score; }
            }
            Fill(bytes, best);
            int length = (side + 8) * scale;
            using var bitmap = new SKBitmap(length, length);
            using var canvas = new SKCanvas(bitmap);
            canvas.Clear(SKColors.White);
            using var paint = new SKPaint { Color = SKColors.Black, IsAntialias = false };
            for (int y = 0; y < side; y++)
                for (int x = 0; x < side; x++)
                    if (dark[x,y]) canvas.DrawRect((x + 4) * scale, (y + 4) * scale, scale, scale, paint);
            using var image = SKImage.FromBitmap(bitmap);
            using var png = image.Encode(SKEncodedImageFormat.Png, 100);
            return png.ToArray();
        }
    }
}
