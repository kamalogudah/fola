# Cryptography and secure random

`Fola::Crypto` provides SHA-256 and SHA-512 digests, HMAC, Argon2id password
hashing, and constant-time comparison. `Random::Secure` draws from the
operating system's cryptographic random number generator. Both are built in.
`require 'fola/crypto'` and `require 'securerandom'` are optional. The latter
does not define Ruby’s `SecureRandom` constant. Use `Random::Secure`.

The primitives come from Zig's standard library (`std.crypto`). Zig code can
use them directly as `fola.crypto`.

## Digests

```ruby
Fola::Crypto::SHA256.hexdigest("hello")
# => "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
Fola::Crypto::SHA256.digest("hello").size  # => 32 (raw bytes)
Fola::Crypto::SHA256.base64digest("hello") # => "LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ="
Fola::Crypto::SHA512.hexdigest("abc")      # 128 hex digits
```

`digest` returns the raw bytes, `hexdigest` returns lowercase hex, and
`base64digest` returns standard padded Base64. A digest of a tainted String
is tainted too (see [taint checking](security.md#taint-checking)).

## HMAC

```ruby
Fola::Crypto::HMAC.hexdigest(:sha256, key, message)
Fola::Crypto::HMAC.digest("SHA-512", key, message)
Fola::Crypto::HMAC.base64digest(Fola::Crypto::SHA256, key, message)
```

The algorithm can be `:sha256` or `:sha512`, the same names as a String in
any case with or without a dash, or the `Fola::Crypto::SHA256` or `SHA512`
module. Any other algorithm raises `ArgumentError`.

## Comparing secrets

Use `Fola::Crypto.secure_compare(a, b)` to check tokens, MACs, and API keys.
Do not use `==` for this.

```ruby
Fola::Crypto.secure_compare(params["signature"], expected) # => true / false
```

`==` stops at the first byte that differs, so its timing can reveal how much
of a guess is right. `secure_compare` first hashes both Strings to SHA-256,
then compares the digests in constant time. It does not reveal where the
Strings differ or how long the expected one is.

## Passwords

```ruby
hash = Fola::Crypto::Password.create(password)
# => "$argon2id$v=19$m=19456,t=2,p=1$<salt>$<hash>"

Fola::Crypto::Password.verify(attempt, hash) # => true / false
```

`create` (also called `hash`) runs Argon2id with a fresh random 32-byte salt.
It returns a PHC string that stores the algorithm, cost, salt, and hash
together, so you only need to keep that one String. The default cost is
OWASP's recommendation: 19 MiB of memory (`m: 19456`, in KiB), 2 passes
(`t: 2`), and 1 lane (`p: 1`). You can pass your own values:

```ruby
Fola::Crypto::Password.create(password, m: 65536, t: 3) # 64 MiB, 3 passes
```

`m:` must be at least `8 * p:`. `verify` reads the cost from the stored
hash, so hashes made with older settings still verify after you change the
defaults. A wrong password returns `false`. A String that is not an Argon2
PHC hash raises `Fola::Crypto::Error`, which is a `StandardError`.

## Random::Secure

```ruby
Random::Secure.bytes(16)            # 16 raw random bytes
Random::Secure.hex                  # 32 hex digits (16 bytes); hex(n) for n bytes
Random::Secure.base64               # Base64 of 16 bytes; base64(n)
Random::Secure.urlsafe_base64       # URL-safe, unpadded; urlsafe_base64(n, true) pads
Random::Secure.alphanumeric(20)     # A-Z, a-z, 0-9
Random::Secure.uuid                 # random (version 4) UUID
Random::Secure.random_number        # Float in [0, 1)
Random::Secure.random_number(6)     # Integer in 0...6
Random::Secure.random_number(1..6)  # Integer in 1..6
Random::Secure.random_number(2.5)   # Float in [0, 2.5)
```

`rand` is an alias for `random_number`, and `random_bytes` is an alias for
`bytes`. Integer results are uniform. Draws that would cause modulo bias are
thrown away and drawn again. Each call reads fresh entropy from the
operating system and does not depend on random state kept in the process.
It works inside `Fola::Sandbox.run`.

Use `Random::Secure` for tokens, keys, salts, and anything an attacker must
not guess. `Random` and `rand` are seeded, repeatable generators for
simulations and tests. They are not suitable for secrets.
