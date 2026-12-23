// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import com.floe.android.ToolboxMath.Quantity
import java.io.ByteArrayInputStream
import java.io.IOException
import java.io.InputStream
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class ToolboxLocalTest {
    private val abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    private val other = "0".repeat(64)

    @Test fun arithmeticToConverter() {
        val value = ToolboxMath.evaluate("2+3*4")
        assertEquals("14", ToolboxMath.display(value))
        assertEquals(840.0, Quantity.TIME.convert(ToolboxMath.display(value).toDouble(),"h","min"),0.0)
        assertEquals(90.0, Quantity.TIME.convert(1.5,"h","min"),0.0)
        assertEquals(1048576.0, Quantity.STORAGE.convert(1.0,"MiB","B"),0.0)
        assertEquals(1000000.0, Quantity.STORAGE.convert(1.0,"MB","B"),0.0)
    }

    @Test fun nineCategoriesRoundTrip() {
        assertEquals(9, Quantity.entries.size)
        for (q in Quantity.entries) for (from in q.symbols) for (to in q.symbols) {
            val value = q.convert(23.0,from,to)
            assertEquals(23.0,q.convert(value,to,from),1e-9)
        }
        assertEquals(32.0,Quantity.TEMP.convert(0.0,"°C","°F"),1e-9)
        assertEquals(0.0,Quantity.TEMP.convert(-459.67,"°F","K"),1e-9)
        assertThrows(IllegalArgumentException::class.java) { Quantity.TEMP.convert(-0.01,"K","°C") }
        assertThrows(IllegalArgumentException::class.java) { Quantity.LENGTH.convert(1.0,"s","km") }
    }

    @Test fun calculatorPadAndUnicodeBackspace() {
        val input = listOf("√","9",")","+","2","x²").fold("",ToolboxMath::press)
        assertEquals(7.0,ToolboxMath.evaluate(input),0.0)
        val negative = ToolboxMath.press(input,"±")
        assertEquals(-7.0,ToolboxMath.evaluate(negative),0.0)
        assertEquals(input,ToolboxMath.press(negative,"±"))
        assertEquals("3",ToolboxMath.press("3😀","⌫"))
        assertEquals("",ToolboxMath.press("9","AC"))
        assertEquals("",ToolboxMath.press("","⌫"))
    }

    @Test fun precedenceAndAngles() {
        assertEquals(512.0,ToolboxMath.evaluate("2^3^2"),0.0)
        assertEquals(-4.0,ToolboxMath.evaluate("-2^2"),0.0)
        assertEquals(0.25,ToolboxMath.evaluate("2^-2"),0.0)
        assertEquals(0.5,ToolboxMath.evaluate("sin(30)"),1e-9)
        assertEquals(1.0,ToolboxMath.evaluate("sin(π÷2)",true),1e-9)
        assertEquals(11.0,ToolboxMath.evaluate("sqrt(9)×3+1e-1*20"),1e-9)
    }

    @Test fun calculatorBounds() {
        listOf("", " ", "2/0", "sqrt(-1)", "ln(0)", "1e999", "tan(90)", "1a", "2+",
            "a()", "9".repeat(513), "1^".repeat(100)+"2","(".repeat(200)+"1"+")".repeat(200)
        ).forEach { assertThrows(IllegalArgumentException::class.java) { ToolboxMath.evaluate(it) } }
    }

    @Test fun jsonKeepsStringsLargeNumbersAndDuplicateKeys() {
        val source = """ { "z" : [ true, null, "a\"{}" ], "a": 1234567890123456789012345, "a": -1.2e+5 } """
        val pretty = ToolboxText.transform(source,TextOperation.PRETTY)
        assertTrue(pretty.contains("\n  \"z\": ["))
        assertEquals("""{"z":[true,null,"a\"{}"],"a":1234567890123456789012345,"a":-1.2e+5}""",
            ToolboxText.transform(pretty,TextOperation.COMPACT))
        assertEquals("""{"a":1234567890123456789012345,"a":-1.2e+5,"z":[true,null,"a\"{}"]}""",
            ToolboxText.transform(source,TextOperation.SORT))
        assertEquals("""[{"a":1,"b":2},0]""",ToolboxText.transform("""[{"b":2,"a":1},0]""",TextOperation.SORT))
    }

    @Test fun chineseErrorAndStaleOutput() {
        val input = "{\r\n  \"中😀\": ]\n}"
        val draft = TransformDraft("{}",TextOperation.PRETTY,"{}").edit(input)
        val error = assertThrows(JsonPosition::class.java) { ToolboxText.transform(draft.input,draft.operation) }
        assertEquals(2,error.line)
        assertEquals(9,error.column)
        assertNull(draft.output)
        assertEquals(input,draft.input)
        assertEquals("[]",ToolboxText.transform("[]",TextOperation.PRETTY))
    }

    @Test fun rejectsMalformedAndPathologicalJson() {
        listOf("","[1,]","{1:2}","[","]","tru","[00]","{}{}","\"\\u00xx\"","\"a\nb\"",
            "[".repeat(4000)+"]".repeat(4000),"["+"1,".repeat(16000)+"1]", "a".repeat(65537)
        ).forEach { assertThrows(IllegalArgumentException::class.java) { ToolboxText.transform(it,TextOperation.PRETTY) } }
    }

    @Test fun unicodePlusNewlineAndRestore() {
        val text = "甲+ B\n😀/~"
        for (op in listOf(TextOperation.B64, TextOperation.URL)) {
            val original = TransformDraft(text,op,ToolboxText.transform(text,op))
            val next = original.reuse()
            if (op == TextOperation.URL) assertTrue(next.input.contains("%2B%20B%0A"))
            assertEquals(text,ToolboxText.transform(next.input,next.operation))
            assertNull(next.output)
            assertEquals(original, next.undo)
            assertNull(next.edit("new").undo)
        }
        assertEquals("x+y",ToolboxText.transform("x+y",TextOperation.UNURL))
    }

    @Test fun invalidEncodingAndLimits() {
        listOf("%", "%C0%AF", "%XX", "%FF").forEach {
            assertThrows(Exception::class.java) { ToolboxText.transform(it,TextOperation.UNURL) }
        }
        listOf("?", "/w==").forEach {
            assertThrows(Exception::class.java) { ToolboxText.transform(it,TextOperation.UNB64) }
        }
        assertThrows(ToolLimit::class.java) { ToolboxText.transform("中".repeat(8000),TextOperation.URL) }
    }

    @Test fun digestKnownVectors() {
        fun digest(input: String) = ToolboxChecksum.digest(input.byteInputStream(),null,{},{})
        assertEquals(abc,digest("abc"))
        assertEquals("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",digest(""))
        assertEquals(ChecksumMatch.MATCH,ToolboxChecksum.compare("  "+abc.uppercase()+"\n", null, abc))
    }

    @Test fun fileNamesAndDuplicateManifests() {
        val display = "样本 A.txt"
        val line = abc + " *dir/" + display
        fun compare(s: String) = ToolboxChecksum.compare(s, display, abc)
        assertEquals(ChecksumMatch.MATCH,compare("# test\r\n"+other+"  other\r\n"+line))
        assertEquals(ChecksumMatch.MATCH,compare("SHA256 (" + display + ") = "+abc))
        assertEquals(ChecksumMatch.AMBIGUOUS,compare(line+"\n"+other+"  "+display))
        assertEquals(ChecksumMatch.NOT_LISTED,compare(abc+"  other"))
        assertEquals(ChecksumMatch.INVALID,compare(abc.drop(1)))
        assertEquals(ChecksumMatch.INVALID,compare(line+"\nunknown"))
        assertEquals(ChecksumMatch.DIFFERENT,compare(other))
        assertEquals(ChecksumMatch.DIFFERENT,compare(other+"  "+display))
    }

    @Test fun streamIsBoundedAndCancellable() {
        var read = 0L
        val large = object : InputStream() {
            override fun read(): Int = error("No single-byte reads")
            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                assertTrue(length <= 65536)
                read += length
                return length
            }
        }
        var stopped = false
        assertThrows(CancellationException::class.java) {
            ToolboxChecksum.digest(large, 8L shl 30, { if (stopped) throw CancellationException() },
                { stopped = it >= (2L shl 20) })
        }
        assertEquals(2L shl 20,read)
    }

    @Test fun rejectsSizeChangeOrStalledReader() {
        for (length in listOf(1L,4L)) assertThrows(IOException::class.java) {
            ToolboxChecksum.digest("abc".byteInputStream(),length,{},{})
        }
        val stalled = object : ByteArrayInputStream(byteArrayOf(0)) {
            override fun read(buffer: ByteArray, offset: Int, length: Int) = 0
        }
        assertThrows(IOException::class.java) { ToolboxChecksum.digest(stalled,null,{},{}) }
    }

    @Test fun switchingCancelsLateCallbacks() = runBlocking {
        val run = ToolboxRun()
        val results = mutableListOf<String>()
        val gate = CompletableDeferred<Unit>()
        fun slow(fail: Boolean) {
            run.start(this, {
                withContext(NonCancellable) { gate.await() }
                if (fail) throw IOException()
                "stale"
            }, { results.add("stale error") }) { results.add(it) }
        }
        slow(false)
        yield()
        slow(true)
        yield()
        run.cancel()
        run.start(this, { "current" }, { fail("unexpected failure") }) { results.add(it) }
        gate.complete(Unit)
        yield()
        coroutineContext.job.children.toList().joinAll()
        assertEquals(listOf("current"),results)
    }

    @Test fun qrLimitsAndQuietZone() {
        assertEquals(232,ToolboxQr.encode("abc").side)
        for (level in ToolboxQr.Level.entries) {
            val result = ToolboxQr.encode("中文+",level,4)
            assertTrue(result.pixels.take(16*result.side).all { it == -1 })
            assertTrue(result.pixels.any { it != -1 })
            assertThrows(ToolLimit::class.java) { ToolboxQr.encode("文".repeat(100),level) }
        }
        assertThrows(IllegalArgumentException::class.java) { ToolboxQr.encode("") }
        assertThrows(IllegalArgumentException::class.java) { ToolboxQr.encode("abc",scale=10000) }
    }
}
