#include "unlock_crypto.h"

#include <bcrypt.h>
#include <wincrypt.h>

#include <algorithm>
#include <cstring>

namespace unlock {

namespace {

bool Ok(NTSTATUS s) { return s >= 0; }

}  // namespace

bool Random(uint8_t* out, size_t n) {
  return Ok(BCryptGenRandom(nullptr, out, static_cast<ULONG>(n),
                            BCRYPT_USE_SYSTEM_PREFERRED_RNG));
}

std::string Base64(const Bytes& b) {
  DWORD n = 0;
  const DWORD flags = CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF;
  if (!CryptBinaryToStringA(b.data(), static_cast<DWORD>(b.size()), flags,
                            nullptr, &n)) {
    return std::string();
  }
  std::string s(n, '\0');
  if (!CryptBinaryToStringA(b.data(), static_cast<DWORD>(b.size()), flags,
                            s.data(), &n)) {
    return std::string();
  }
  s.resize(n);
  while (!s.empty() && (s.back() == '\0' || s.back() == '\r' || s.back() == '\n')) {
    s.pop_back();
  }
  return s;
}

bool FromBase64(const std::string& s, Bytes* out) {
  DWORD n = 0;
  if (!CryptStringToBinaryA(s.c_str(), static_cast<DWORD>(s.size()),
                            CRYPT_STRING_BASE64, nullptr, &n, nullptr,
                            nullptr)) {
    return false;
  }
  out->resize(n);
  return CryptStringToBinaryA(s.c_str(), static_cast<DWORD>(s.size()),
                              CRYPT_STRING_BASE64, out->data(), &n, nullptr,
                              nullptr) != FALSE;
}

static bool Hash(const Bytes* key, const uint8_t* data, size_t n, Bytes* out) {
  BCRYPT_ALG_HANDLE alg = nullptr;
  BCRYPT_HASH_HANDLE h = nullptr;
  bool ok = false;
  if (Ok(BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr,
                                     key ? BCRYPT_ALG_HANDLE_HMAC_FLAG : 0))) {
    if (Ok(BCryptCreateHash(alg, &h, nullptr, 0,
                            key ? const_cast<PUCHAR>(key->data()) : nullptr,
                            key ? static_cast<ULONG>(key->size()) : 0, 0)) &&
        Ok(BCryptHashData(h, const_cast<PUCHAR>(data), static_cast<ULONG>(n),
                          0))) {
      out->resize(32);
      ok = Ok(BCryptFinishHash(h, out->data(), 32, 0));
    }
    if (h) BCryptDestroyHash(h);
    BCryptCloseAlgorithmProvider(alg, 0);
  }
  return ok;
}

bool Sha256(const Bytes& data, Bytes* out) {
  return Hash(nullptr, data.data(), data.size(), out);
}

bool HmacSha256(const Bytes& key, const std::string& data, Bytes* out) {
  return Hash(&key, reinterpret_cast<const uint8_t*>(data.data()), data.size(),
              out);
}

bool AesGcmOpen(const Bytes& key, const Bytes& sealed, const std::string& aad,
                Bytes* plain) {
  if (key.size() != 32 || sealed.size() < 12 + 16) return false;
  BCRYPT_ALG_HANDLE alg = nullptr;
  BCRYPT_KEY_HANDLE k = nullptr;
  bool ok = false;
  if (!Ok(BCryptOpenAlgorithmProvider(&alg, BCRYPT_AES_ALGORITHM, nullptr, 0))) {
    return false;
  }
  if (Ok(BCryptSetProperty(alg, BCRYPT_CHAINING_MODE,
                           reinterpret_cast<PUCHAR>(
                               const_cast<wchar_t*>(BCRYPT_CHAIN_MODE_GCM)),
                           sizeof(BCRYPT_CHAIN_MODE_GCM), 0)) &&
      Ok(BCryptGenerateSymmetricKey(alg, &k, nullptr, 0,
                                    const_cast<PUCHAR>(key.data()), 32, 0))) {
    Bytes iv(sealed.begin(), sealed.begin() + 12);
    Bytes tag(sealed.end() - 16, sealed.end());
    const size_t n = sealed.size() - 12 - 16;
    BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO info;
    BCRYPT_INIT_AUTH_MODE_INFO(info);
    info.pbNonce = iv.data();
    info.cbNonce = 12;
    info.pbAuthData =
        reinterpret_cast<PUCHAR>(const_cast<char*>(aad.data()));
    info.cbAuthData = static_cast<ULONG>(aad.size());
    info.pbTag = tag.data();
    info.cbTag = 16;
    plain->resize(n);
    ULONG got = 0;
    ok = Ok(BCryptDecrypt(k, const_cast<PUCHAR>(sealed.data() + 12),
                          static_cast<ULONG>(n), &info, nullptr, 0,
                          plain->data(), static_cast<ULONG>(n), &got, 0));
    if (!ok) {
      SecureZeroMemory(plain->data(), plain->size());
      plain->clear();
    }
    BCryptDestroyKey(k);
  }
  BCryptCloseAlgorithmProvider(alg, 0);
  return ok;
}

Ecdh::Ecdh() {
  BCRYPT_ALG_HANDLE alg = nullptr;
  if (!Ok(BCryptOpenAlgorithmProvider(&alg, BCRYPT_ECDH_P256_ALGORITHM,
                                      nullptr, 0))) {
    return;
  }
  BCRYPT_KEY_HANDLE key = nullptr;
  if (Ok(BCryptGenerateKeyPair(alg, &key, 256, 0)) &&
      Ok(BCryptFinalizeKeyPair(key, 0))) {
    alg_ = alg;
    key_ = key;
    return;
  }
  if (key) BCryptDestroyKey(key);
  BCryptCloseAlgorithmProvider(alg, 0);
}

Ecdh::~Ecdh() {
  if (key_) BCryptDestroyKey(static_cast<BCRYPT_KEY_HANDLE>(key_));
  if (alg_) BCryptCloseAlgorithmProvider(static_cast<BCRYPT_ALG_HANDLE>(alg_), 0);
}

Bytes Ecdh::PublicKey() const {
  if (!key_) return Bytes();
  ULONG n = 0;
  if (!Ok(BCryptExportKey(static_cast<BCRYPT_KEY_HANDLE>(key_), nullptr,
                          BCRYPT_ECCPUBLIC_BLOB, nullptr, 0, &n, 0))) {
    return Bytes();
  }
  Bytes blob(n);
  if (!Ok(BCryptExportKey(static_cast<BCRYPT_KEY_HANDLE>(key_), nullptr,
                          BCRYPT_ECCPUBLIC_BLOB, blob.data(), n, &n, 0)) ||
      n < sizeof(BCRYPT_ECCKEY_BLOB) + 64) {
    return Bytes();
  }
  Bytes out;
  out.push_back(0x04);
  out.insert(out.end(), blob.begin() + sizeof(BCRYPT_ECCKEY_BLOB),
             blob.begin() + sizeof(BCRYPT_ECCKEY_BLOB) + 64);
  return out;
}

bool Ecdh::Agree(const Bytes& peer, Bytes* secret) const {
  if (!key_ || peer.size() != 65 || peer[0] != 0x04) return false;
  Bytes blob(sizeof(BCRYPT_ECCKEY_BLOB) + 64);
  auto* h = reinterpret_cast<BCRYPT_ECCKEY_BLOB*>(blob.data());
  h->dwMagic = BCRYPT_ECDH_PUBLIC_P256_MAGIC;
  h->cbKey = 32;
  std::memcpy(blob.data() + sizeof(BCRYPT_ECCKEY_BLOB), peer.data() + 1, 64);
  BCRYPT_KEY_HANDLE pk = nullptr;
  if (!Ok(BCryptImportKeyPair(static_cast<BCRYPT_ALG_HANDLE>(alg_), nullptr,
                              BCRYPT_ECCPUBLIC_BLOB, &pk, blob.data(),
                              static_cast<ULONG>(blob.size()), 0))) {
    return false;
  }
  BCRYPT_SECRET_HANDLE s = nullptr;
  bool ok = false;
  if (Ok(BCryptSecretAgreement(static_cast<BCRYPT_KEY_HANDLE>(key_), pk, &s,
                               0))) {
    secret->resize(32);
    ULONG n = 0;
    ok = Ok(BCryptDeriveKey(s, BCRYPT_KDF_RAW_SECRET, nullptr, secret->data(),
                            32, &n, 0)) &&
         n == 32;
    // Windows gives the raw secret little-endian; everyone else big-endian.
    if (ok) std::reverse(secret->begin(), secret->end());
    BCryptDestroySecret(s);
  }
  BCryptDestroyKey(pk);
  return ok;
}

namespace {

// A text field of a flat JSON object (the messages here have no nesting).
std::string Field(const std::string& j, const char* key) {
  const std::string k = std::string("\"") + key + "\":\"";
  const size_t p = j.find(k);
  if (p == std::string::npos) return std::string();
  std::string out;
  for (size_t i = p + k.size(); i < j.size(); i++) {
    if (j[i] == '\\' && i + 1 < j.size()) {
      out += j[++i];  // \/ and \" (base64 has nothing else to escape)
    } else if (j[i] == '"') {
      return out;
    } else {
      out += j[i];
    }
  }
  return std::string();
}

}  // namespace

bool WakeGuard::AllowedSource(uint32_t ip) {
  const auto in = [ip](uint32_t net, int bits) {
    return (ip >> (32 - bits)) == (net >> (32 - bits));
  };
  return in(0x0A000000, 8) ||   // 10/8
         in(0xAC100000, 12) ||  // 172.16/12
         in(0xC0A80000, 16) ||  // 192.168/16
         in(0xA9FE0000, 16) ||  // 169.254/16 (cable)
         in(0x64400000, 10);    // 100.64/10 (Tailscale)
}

bool WakeGuard::Accept(const std::string& msg, const std::string& pc,
                       const Bytes& rk, uint32_t ip, unsigned long long mono,
                       long long unix_now) {
  const auto recent = [mono](std::vector<unsigned long long>* v) {
    v->erase(std::remove_if(v->begin(), v->end(),
                            [mono](unsigned long long t) {
                              return mono - t > 60;
                            }),
             v->end());
    return v->size();
  };
  if (!AllowedSource(ip) || recent(&tries_) >= 30 ||
      recent(&accepted_) >= 6) {
    return false;
  }
  tries_.push_back(mono);
  if (msg.size() > 1024 || Field(msg, "t") != "unlock!" ||
      Field(msg, "pc") != pc) {
    return false;
  }
  const std::string ts = Field(msg, "ts"), n = Field(msg, "n");
  Bytes m, want, nb;
  if (ts.empty() || ts.size() > 12 ||
      ts.find_first_not_of("0123456789") != std::string::npos ||
      !FromBase64(n, &nb) || nb.size() != 16 ||
      !FromBase64(Field(msg, "m"), &m) || m.size() != 32) {
    return false;
  }
  const long long t = std::stoll(ts);
  if (t < unix_now - 30 || t > unix_now + 30) return false;
  if (std::find(seen_.begin(), seen_.end(), n) != seen_.end()) return false;
  if (!HmacSha256(rk, "unlock!|" + pc + "|" + ts + "|" + n, &want)) {
    return false;
  }
  uint8_t diff = 0;
  for (size_t i = 0; i < 32; i++) diff |= m[i] ^ want[i];
  if (diff != 0) return false;
  seen_.push_back(n);
  if (seen_.size() > 64) seen_.erase(seen_.begin());
  accepted_.push_back(mono);
  return true;
}

}  // namespace unlock
