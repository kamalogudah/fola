# Integer, Float and Math

Fola has two numeric classes. `Integer` is arbitrary-precision: a value
that overflows 64 bits silently becomes a big integer and arithmetic keeps
going. `Float` is an IEEE-754 double. Both sit under `Numeric`, and
`Comparable` and `<=>` work across them (`1 == 1.0` is true).

```ruby
2 ** 100          # => 1267650600228229401496703205376
10 / 3            # => 3        (Integer division floors)
-7 / 2            # => -4
10.0 / 3          # => 3.3333333333333335
2 ** -1           # => 0.5      (a negative exponent gives a Float)
```

Differences from Ruby to be aware of:

- Dividing a Float by zero raises `ZeroDivisionError` rather than returning
  `Infinity` or `NaN`. Use `Float::INFINITY` and `Float::NAN` when you need
  them.
- `puts` and `p` print a whole Float without its fractional part (`p 3.0`
  shows `3`). `Float#to_s` keeps it: `3.0.to_s # => "3.0"`.
- `times`, `upto`, `downto` and `step` need a block; without one they raise
  rather than returning an Enumerator. Use a Range (`(1..3).to_a`) instead.
- `Float#to_r` returns `[numerator, denominator]`, not a `Rational`.

## Integer

| Method | Description |
|---|---|
| `to_i`, `to_int` | The Integer itself. |
| `to_f` | The nearest Float. |
| `to_s(base = 10)`, `inspect` | Digits in `base` (2-36): `255.to_s(16) # => "ff"`. |
| `to_sym` | A Symbol of the decimal digits. |
| `chr` | The one-byte String with this code: `65.chr # => "A"`. |
| `ord` | The Integer itself. |
| `ceil(ndigits = 0)`, `floor(ndigits = 0)`, `truncate(ndigits = 0)`, `round(ndigits = 0)` | With a negative `ndigits`, round to that power of ten: `1234.round(-2) # => 1200`, `15.ceil(-1) # => 20`. Halves round away from zero. |
| `abs`, `magnitude` | Absolute value. |
| `even?`, `odd?` | Parity. |
| `zero?`, `positive?`, `negative?` | Sign tests. |
| `nonzero?` | `nil` for zero, otherwise the Integer itself. |
| `finite?`, `infinite?`, `nan?` | Always `true`, `nil` and `false`, so code can test any number. |
| `succ`, `next`, `pred` | Plus or minus one. |
| `times { \|i\| }` | Yield `0` up to `self - 1`. |
| `upto(limit) { \|i\| }`, `downto(limit) { \|i\| }` | Yield each Integer to `limit`, inclusive. |
| `step(limit, step = 1) { \|i\| }` | Yield `self`, `self + step`, ... while not past `limit`; a negative `step` counts down. Integer steps only. |
| `gcd(other)`, `lcm(other)` | Greatest common divisor, least common multiple. |
| `div(other)` | Floored integer division: `-7.div(2) # => -4`. |
| `modulo(other)` | Floored remainder, with the sign of `other` (same as `%`): `-7.modulo(3) # => 2`. |
| `remainder(other)` | Truncated remainder, with the sign of `self`: `-7.remainder(3) # => -1`. |
| `divmod(other)` | `[div, modulo]`: `-7.divmod(2) # => [-4, 1]`. |
| `fdiv(other)` | Float division: `7.fdiv(2) # => 3.5`. |
| `<=>` | `-1`, `0` or `1` against any number. |
| `between?(min, max)` | Whether `min <= self <= max`. |
| `clamp(min, max)` | `min` if below it, `max` if above it, otherwise `self`: `15.clamp(1, 10) # => 10`. |

The usual operators work as in Ruby: `+ - * / % **`, comparisons, and the
bitwise `& | ^ << >>` on Integers (unary `~` isn't supported yet). As in
Ruby, `<<` past 64 bits gives a big Integer (`1 << 70 # =>
1180591620717411303424`), `>>` rounds toward negative infinity (`-7 >> 1 #
=> -4`), and a negative count shifts the other way. Big integers support
arithmetic, comparison, shifts, `to_s`, parity and sign tests.

## Float

| Method | Description |
|---|---|
| `to_i`, `to_int` | Truncate toward zero. A Float beyond the 64-bit range becomes a big Integer: `1e20.to_i # => 100000000000000000000`. `Infinity` and `NaN` raise `TypeError`. |
| `to_f` | The Float itself. |
| `to_s`, `inspect` | Shortest round-tripping digits, always with a fractional part: `3.0.to_s # => "3.0"`; `"Infinity"`, `"-Infinity"`, `"NaN"`. |
| `to_r` | The exact value as `[numerator, denominator]`: `0.75.to_r # => [3, 4]`. |
| `ceil(ndigits = 0)`, `floor(ndigits = 0)`, `truncate(ndigits = 0)`, `round(ndigits = 0)` | With `ndigits <= 0`, an Integer (`3.7.round # => 4`, `-3.7.ceil # => -3`); with `ndigits > 0`, a Float with that many decimals (`3.14159.round(2) # => 3.14`). Halves round away from zero (`2.5.round # => 3`). |
| `abs`, `magnitude` | Absolute value. |
| `finite?`, `nan?` | IEEE-754 classification. |
| `infinite?` | `1` for `Infinity`, `-1` for `-Infinity`, otherwise `nil`. |
| `zero?`, `positive?`, `negative?` | Sign tests. |
| `nonzero?` | `nil` for `0.0`, otherwise the Float. |
| `divmod(other)` | `[floor(self / other), remainder]`, the quotient as an Integer: `7.0.divmod(2) # => [3, 1.0]`. |
| `modulo(other)` | Floored remainder (same as `%`): `7.5.modulo(2) # => 1.5`. |
| `quo(other)`, `fdiv(other)` | Float division. |
| `<=>` | `-1`, `0` or `1` against any number. |
| `between?(min, max)`, `clamp(min, max)` | As for Integer. |

Constants: `Float::INFINITY`, `Float::NAN`.

## Math

Module functions, each taking Integers or Floats and returning a Float:
`Math.sqrt`, `cbrt`, `exp`, `log(x, base = e)`, `log2`, `log10`, `sin`,
`cos`, `tan`, `asin`, `acos`, `atan`, `atan2(y, x)`, `sinh`, `cosh`,
`tanh`, `asinh`, `acosh`, `atanh`, `hypot(x, y)`, `erf`, `erfc`, `gamma`,
`lgamma`, `frexp(x)` (`[fraction, exponent]`), and `ldexp(fraction,
exponent)`. Constants: `Math::PI`, `Math::E`.

```ruby
Math.sqrt(16)       # => 4.0
Math.hypot(3, 4)    # => 5.0
Math.log(8, 2)      # => 3.0
Math.frexp(8.0)     # => [0.5, 4]
```

## Rational and Complex

`Rational(6, 4)` builds a reduced fraction (`(3/2)`) and `Complex(1, 2)` a
complex number, each with `numerator`/`denominator` or `real`/`imaginary`
and conversions (`to_f`, `to_i`, `to_s`); arithmetic between them isn't
supported yet. `Kernel#rand` and `Random` produce random numbers (see
[Kernel](kernel.md)).
