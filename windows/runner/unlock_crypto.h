#ifndef RUNNER_UNLOCK_CRYPTO_H_
#define RUNNER_UNLOCK_CRYPTO_H_

// "Lås upp med telefonen": the phone keeps the key K behind its fingerprint;
// the PC keeps only the Windows password encrypted with K. At the sign-in
// screen the PC asks the phone (UDP 47823, see unlock_provider.cpp):
//
//   PC → phone  {"t":"unlock?","v":1,"pc","name","n","e","m"}
//     n: 16 random bytes, e: the PC's one-time P-256 public key (65 bytes,
//     uncompressed), m: HMAC-SHA256(rk, "unlock?|" + pc + "|" + n + "|" + e)
//     with the base64 texts of n and e; rk is a key shared at setup (it
//     only lets the PC ask, never unlock).
//   phone → PC  {"t":"unlock","v":1,"n","ok":false}             declined
//               {"t":"unlock","v":1,"n","e","c"}                approved
//     e: the phone's one-time P-256 public key; c: iv(12) | AES-256-GCM
//     ciphertext of K | tag(16), key = SHA-256(ECDH secret (big-endian X) |
//     n bytes), additional data "omnidrop-unlock|" + pc + "|" + n (base64).
//
// The phone may also ask to be asked (a button or gesture on it), to the
// computer's UDP 47824:
//
//   phone → computer  {"t":"unlock!","v":1,"pc","ts","n","m"}
//     ts: Unix seconds as text, n: 16 random bytes (base64),
//     m: HMAC-SHA256(rk, "unlock!|" + pc + "|" + ts + "|" + n).
//   The computer then asks that address as above. It accepts this only
//   from home-network and Tailscale addresses, within 30 s of its clock,
//   each n once, a few times a minute. Nothing opens without the owner's
//   approval on the phone: a forged one can only make it ask.
//
// The password blob is iv(12) | AES-256-GCM(K, UTF-8 password) | tag(16),
// additional data "omnidrop-pw".

#include <windows.h>

#include <cstdint>
#include <string>
#include <vector>

namespace unlock {

using Bytes = std::vector<uint8_t>;

constexpr unsigned short kPort = 47823;
constexpr unsigned short kWakePort = 47824;

bool Random(uint8_t* out, size_t n);
std::string Base64(const Bytes& b);
bool FromBase64(const std::string& s, Bytes* out);
bool Sha256(const Bytes& data, Bytes* out);
bool HmacSha256(const Bytes& key, const std::string& data, Bytes* out);
// iv(12) | ciphertext | tag(16) → plaintext.
bool AesGcmOpen(const Bytes& key, const Bytes& sealed, const std::string& aad,
                Bytes* plain);

// One-time P-256 key pair for ECDH.
// Checks "unlock!" messages (see above); remembers what it has seen.
class WakeGuard {
 public:
  // [ip]: the sender, host byte order. [mono]: a clock in seconds that
  // never goes back; [unix_now]: the wall clock.
  bool Accept(const std::string& msg, const std::string& pc, const Bytes& rk,
              uint32_t ip, unsigned long long mono, long long unix_now);
  static bool AllowedSource(uint32_t ip);

 private:
  std::vector<std::string> seen_;
  std::vector<unsigned long long> tries_, accepted_;
};

class Ecdh {
 public:
  Ecdh();
  ~Ecdh();
  bool ok() const { return key_ != nullptr; }
  // 0x04 | X | Y.
  Bytes PublicKey() const;
  // The shared secret (X coordinate, big-endian) with [peer] (0x04|X|Y).
  bool Agree(const Bytes& peer, Bytes* secret) const;

 private:
  void* alg_ = nullptr;
  void* key_ = nullptr;
};

}  // namespace unlock

#endif  // RUNNER_UNLOCK_CRYPTO_H_
