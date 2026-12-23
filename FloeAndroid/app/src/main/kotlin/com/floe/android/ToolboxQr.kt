// SPDX-License-Identifier: MPL-2.0
package com.floe.android

/** Local QR Model 2 byte symbols, versions 1–6 (one alignment target), with a four-module border.
 * Version bounds keep the largest output at 784 x 784 even at 16x. UTF-8 uses ECI 26.
 */
internal object ToolboxQr {
    private val total = intArrayOf(26,44,70,100,134,172)
    enum class Level(val format: Int, val blocks: List<Int>, val parity: List<Int>) {
        L(1, listOf(1,1,1,1,1,2), listOf(7,10,15,20,26,18)),
        M(0, listOf(1,1,1,2,2,4), listOf(10,16,26,18,24,16)),
        Q(3, listOf(1,1,2,2,4,4), listOf(13,22,18,26,18,24)),
        H(2, listOf(1,1,2,4,4,4), listOf(17,28,22,16,22,28));

        fun data(index: Int) = total[index] - blocks[index] * parity[index]
    }

    class Symbol(val side: Int, val pixels: IntArray)

    fun encode(text: String, level: Level = Level.M, scale: Int = 8): Symbol {
        require(text.isNotEmpty() && scale in 1..16)
        if (text.length > 134) throw ToolLimit()
        val bytes = text.encodeToByteArray(throwOnInvalidSequence = true)
        val utf8 = bytes.any { it < 0 }
        val numeric = text.all { it in '0'..'9' }
        val required = if (numeric) {
            val bits = 14 + 10 * (text.length / 3) + listOf(0,4,7)[text.length % 3]
            (bits + 7) / 8
        } else bytes.size + if (utf8) 3 else 2
        val index = total.indices.firstOrNull { level.data(it) >= required } ?: throw ToolLimit()
        val data = IntArray(level.data(index))
        var pos = 0
        fun bits(n: Int, count: Int) {
            for (i in count - 1 downTo 0) {
                val bit = (n ushr i) and 1
                data[pos / 8] = data[pos / 8] or (bit shl (7 - pos % 8))
                pos++
            }
        }
        if (numeric) {
            bits(1, 4)
            bits(text.length, 10)
            for (group in text.chunked(3)) bits(group.toInt(), 1 + group.length * 3)
        } else {
            if (utf8) { bits(7, 4); bits(26, 8) }
            bits(4, 4)
            bits(bytes.size, 8)
            for (b in bytes) bits(b.toInt(), 8)
        }
        pos = minOf(pos + 4, data.size * 8)
        pos = (pos + 7) / 8 * 8
        var pad = 236
        while (pos < data.size * 8) {
            bits(pad, 8)
            pad = 253 - pad
        }
        val words = interleave(data, level.blocks[index], level.parity[index])
        val grid = Grid(21 + 4 * index)
        val best = (0..7).minBy { mask -> grid.draw(words, level.format, mask); grid.penalty() }
        grid.draw(words, level.format, best)
        val side = (grid.size + 8) * scale
        val pixels = IntArray(side * side) { -1 }
        for (y in grid.cells.indices) for (x in grid.cells.indices) if (grid.cells[y][x]) {
            for (row in 0 until scale) {
                val start = ((y + 4) * scale + row) * side + (x + 4) * scale
                pixels.fill(0xff000000.toInt(), start, start + scale)
            }
        }
        return Symbol(side, pixels)
    }

    private fun product(a: Int, b: Int): Int {
        var result = 0
        for (i in 7 downTo 0) {
            result = result shl 1
            if (result >= 256) result = result xor 0x11d
            if (b and (1 shl i) != 0) result = result xor a
        }
        return result
    }

    private fun interleave(data: IntArray, blocks: Int, parity: Int): IntArray {
        // Reed–Solomon remainder for each block. Longer blocks follow the shorter ones.
        var polynomial = intArrayOf(1)
        var root = 1
        repeat(parity) {
            val next = IntArray(polynomial.size + 1)
            for ((i, coefficient) in polynomial.withIndex()) {
                next[i] = next[i] xor coefficient
                next[i + 1] = product(coefficient, root)
            }
            polynomial = next
            root = product(root, 2)
        }
        val parts = Array(blocks) { i ->
            val len = data.size / blocks + if (i >= blocks - data.size % blocks) 1 else 0
            IntArray(len + parity)
        }
        var offset = 0
        for (part in parts) {
            val len = part.size - parity
            data.copyInto(part, 0, offset, offset + len)
            for (i in 0 until len) {
                val coefficient = part[i]
                for (j in 1..parity) part[i + j] = part[i + j] xor product(polynomial[j], coefficient)
            }
            data.copyInto(part, 0, offset, offset + len)
            offset += len
        }
        val result = IntArray(data.size + blocks * parity)
        var p = 0
        for (i in 0 until parts.last().size - parity) for (part in parts) {
            if (i < part.size - parity) result[p++] = part[i]
        }
        for (i in 0 until parity) for (part in parts) result[p++] = part[part.size - parity + i]
        return result
    }

    private class Grid(val size: Int) {
        val cells = Array(size) { BooleanArray(size) }
        private val reserved = Array(size) { BooleanArray(size) }

        private fun mark(x: Int, y: Int, dark: Boolean) {
            cells[y][x] = dark
            reserved[y][x] = true
        }

        init {
            for (i in 0 until size) {
                mark(i, 6, i % 2 == 0)
                mark(6, i, i % 2 == 0)
            }
            for ((cx, cy) in listOf(3 to 3, size-4 to 3, 3 to size-4)) {
                for (dy in -4..4) for (dx in -4..4) {
                    if (cy+dy in cells.indices && cx+dx in cells.indices) {
                        val ring = maxOf(kotlin.math.abs(dx), kotlin.math.abs(dy))
                        mark(cx+dx, cy+dy, ring != 2 && ring != 4)
                    }
                }
            }
            if (size > 21) for (dy in -2..2) for (dx in -2..2) {
                mark(size-7+dx, size-7+dy, maxOf(kotlin.math.abs(dx), kotlin.math.abs(dy)) != 1)
            }
        }

        fun draw(words: IntArray, format: Int, mask: Int) {
            val header = format * 8 + mask
            var remainder = header shl 10
            for (shift in 4 downTo 0) {
                if (remainder and (1024 shl shift) != 0) remainder = remainder xor (0x537 shl shift)
            }
            val info = (header shl 10) xor remainder xor 0x5412
            for (i in 0..14) {
                val bit = info and (1 shl i) != 0
                if (i < 8) mark(size-1-i,8,bit) else mark(8,size-15+i,bit)
                if (i < 8) mark(8, if (i < 6) i else i+1, bit)
                else mark(if (i == 8) 7 else 14-i, 8, bit)
            }
            mark(8,size-8,true)
            var p = 0
            var right = size-1
            var up = true
            while (right > 0) {
                if (right == 6) right--
                for (row in cells.indices) {
                    val y = if (up) size-1-row else row
                    for (x in right downTo right-1) {
                        if (reserved[y][x]) continue
                        val bit = p < words.size * 8 && words[p/8] and (128 shr (p%8)) != 0
                        val flip = when (mask) {
                            0 -> (x+y)%2 == 0
                            1 -> y%2 == 0
                            2 -> x%3 == 0
                            3 -> (x+y)%3 == 0
                            4 -> (y/2+x/3)%2 == 0
                            5 -> x*y%2+x*y%3 == 0
                            6 -> (x*y%2+x*y%3)%2 == 0
                            else -> ((x+y)%2+x*y%3)%2 == 0
                        }
                        cells[y][x] = bit xor flip
                        p++
                    }
                }
                up = !up
                right -= 2
            }
        }

        fun penalty(): Int {
            var score = 0
            var dark = 0
            for (r in cells.indices) for (axis in 0..1) {
                // Include the outer light border for finder-like run ratios at any scale.
                val runs = mutableListOf(size)
                for (c in cells.indices) {
                    val bit = if (axis == 0) cells[r][c] else cells[c][r]
                    if (axis == 0) {
                        if (bit) dark++
                        if (r > 0 && c > 0 && cells[r-1][c] == bit && cells[r][c-1] == bit && cells[r-1][c-1] == bit) score += 3
                    }
                    if (bit == (runs.lastIndex % 2 == 1)) runs[runs.lastIndex]++ else runs.add(1)
                }
                runs[0] -= size
                for (n in runs) if (n >= 5) score += n - 2
                runs[0] += size
                if (runs.size % 2 == 0) runs.add(size) else runs[runs.lastIndex] += size
                for (i in 1 until runs.size - 5 step 2) {
                    val n = runs[i]
                    if (runs[i+1] == n && runs[i+2] == 3*n && runs[i+3] == n && runs[i+4] == n) {
                        if (runs[i-1] >= 4*n && runs[i+5] >= n) score += 40
                        if (runs[i+5] >= 4*n && runs[i-1] >= n) score += 40
                    }
                }
            }
            return score + 10 * (kotlin.math.abs(20 * dark - 10 * size * size) / (size * size))
        }
    }
}
