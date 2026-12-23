// SPDX-License-Identifier: MPL-2.0
package com.floe.android

import java.math.BigDecimal
import kotlin.math.*

/** Arithmetic only. Bounded expression and nesting, no interpreter or host calls. */
internal object ToolboxMath {
    fun evaluate(expression: String, radians: Boolean = false): Double {
        require(expression.length in 1..512)
        return Parser(expression.replace('×','*').replace('÷','/').replace('−','-').replace("π","pi"), radians).run {
            val result = parse(0, 0)
            require(peek() == null)
            result
        }
    }

    fun press(input: String, key: String): String {
        val next = when (key) {
            "AC" -> ""
            "⌫" -> if (input.isEmpty()) "" else input.substring(0,input.offsetByCodePoints(input.length,-1))
            "±" -> when {
                input.isEmpty() -> "-"
                input.startsWith("-(") && input.endsWith(")") &&
                    runCatching { evaluate(input.substring(2,input.lastIndex)) }.isSuccess ->
                    input.substring(2,input.lastIndex)
                else -> "-(" + input + ")"
            }
            "√" -> input + "sqrt("
            "x²" -> input + "^2"
            "sin","cos","tan","ln","log" -> input + key + "("
            else -> input + key
        }
        return if (next.length <= 512) next else input
    }

    fun display(number: Double): String =
        BigDecimal.valueOf(number).stripTrailingZeros().let {
            if (it.scale() in -15..16) it.toPlainString() else it.toString()
        }

    private class Parser(val input: String, val radians: Boolean) {
        var pos = 0
        fun peek(): Char? {
            while (input.getOrNull(pos)?.isWhitespace() == true) pos++
            return input.getOrNull(pos)
        }

        fun parse(min: Int, depth: Int): Double {
            require(depth < 32)
            val ch = requireNotNull(peek())
            pos++
            var value = when (ch) {
                '-' -> -parse(3, depth + 1)
                '+' -> parse(3, depth + 1)
                '(' -> group(depth)
                in 'a'..'z' -> {
                    val start = pos - 1
                    while (pos < input.length && input[pos] in 'a'..'z') pos++
                    when (val name = input.substring(start, pos)) {
                        "pi" -> PI
                        "e" -> E
                        else -> {
                            require(peek() == '(')
                            pos++
                            function(name, group(depth))
                        }
                    }
                }
                else -> {
                    val token = requireNotNull(number.matchAt(input, pos - 1))
                    pos = token.range.last + 1
                    token.value.toDouble()
                }
            }
            while (true) {
                require(value.isFinite())
                val op = peek()
                val precedence = when (op) {
                    '+','-' -> 1
                    '*','/' -> 2
                    '^' -> 3
                    else -> return value
                }
                if (precedence < min) return value
                pos++
                val right = parse(if (op == '^') precedence else precedence + 1, depth + 1)
                value = when (op) {
                    '+' -> value + right
                    '-' -> value - right
                    '*' -> value * right
                    '/' -> value / right
                    else -> value.pow(right)
                }
            }
        }

        private fun group(depth: Int): Double {
            val value = parse(0, depth + 1)
            require(peek() == ')')
            pos++
            return value
        }

        private fun function(name: String, x: Double): Double {
            val angle = if (radians) x else Math.toRadians(x)
            fun inverse(a: Double) = if (radians) a else Math.toDegrees(a)
            return when (name) {
                "sqrt" -> sqrt(x)
                "cbrt" -> Math.cbrt(x)
                "log" -> log10(x)
                "ln" -> ln(x)
                "exp" -> exp(x)
                "sin" -> sin(angle)
                "cos" -> cos(angle)
                "tan" -> { require(abs(cos(angle)) > 1e-14); tan(angle) }
                "asin" -> inverse(asin(x))
                "acos" -> inverse(acos(x))
                "atan" -> inverse(atan(x))
                else -> throw IllegalArgumentException()
            }
        }
    }

    private val number = Regex("""(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[Ee][+-]?[0-9]+)?""")

    // Factors and temperature offsets use the same bases as EverydayUnitConverter.
    enum class Quantity(val zh: String, val en: String, vararg entries: Pair<String, Double>) {
        LENGTH("长度","Length","m" to 1.0,"cm" to .01,"mm" to .001,"km" to 1000.0,"in" to .0254,
            "ft" to .3048,"yd" to .9144,"mi" to 1609.344),
        AREA("面积","Area","m²" to 1.0,"cm²" to .0001,"mm²" to 1e-6,"km²" to 1e6,
            "ha" to 1e4,"ft²" to .09290304,"ac" to 4046.8564224),
        VOLUME("体积","Volume","L" to .001,"mL" to 1e-6,"cm³" to 1e-6,"m³" to 1.0,
            "ft³" to .028316846592,"US gal" to .003785411784),
        TEMP("温度","Temperature","°C" to 1.0,"°F" to 5.0/9,"K" to 1.0),
        PRESSURE("压力","Pressure","Pa" to 1.0,"kPa" to 1000.0,"bar" to 1e5,"atm" to 101325.0,
            "psi" to 6894.757293168,"mmHg" to 133.322387415),
        MASS("质量","Mass","kg" to 1.0,"g" to .001,"mg" to 1e-6,"t" to 1000.0,
            "oz" to .028349523125,"lb" to .45359237),
        SPEED("速度","Speed","m/s" to 1.0,"km/h" to 1.0/3.6,"mph" to .44704,"kn" to 1852.0/3600,"ft/s" to .3048),
        TIME("时间","Time","h" to 3600.0,"min" to 60.0,"s" to 1.0,"ms" to .001,"d" to 86400.0,"wk" to 604800.0),
        STORAGE("数据容量","Data size","MB" to 1e6,"B" to 1.0,"kB" to 1e3,"GB" to 1e9,"TB" to 1e12,
            "KiB" to 1024.0,"MiB" to 1048576.0,"GiB" to 1073741824.0,"TiB" to 1099511627776.0);

        private val factors = entries.toMap()
        val symbols = factors.keys.toList()

        fun convert(value: Double, from: String, to: String): Double {
            require(value.isFinite() && from in factors && to in factors)
            if (this == TEMP) require(value >= when (from) {
                "°F" -> -459.67
                "K" -> 0.0
                else -> -273.15
            })
            fun offset(symbol: String) = when (symbol) {
                "°F" -> -160.0 / 9
                "K" -> -273.15
                else -> 0.0
            }
            if (from == to) return value
            val base = value * factors.getValue(from) + offset(from)
            val result = (base - offset(to)) / factors.getValue(to)
            require(result.isFinite())
            return if (this == TEMP && abs(result) < 1e-12) 0.0 else result
        }
    }
}
