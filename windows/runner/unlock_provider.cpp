// omnidrop_unlock.dll: a sign-in tile, "Lås upp med telefonen", next to
// Windows' own (PIN, password…; nothing is hidden or replaced). Choosing it
// asks the paired phone (unlock_crypto.h), and so does the sign-in screen
// showing up, whatever tile is chosen; once its owner confirms with the
// fingerprint, the phone sends the key that opens the stored Windows
// password, and Windows signs in with it. Loaded by LogonUI as SYSTEM:
// everything here is defensive (no exceptions, every failure just shows on
// the tile), so the other tiles always keep working.
#include <winsock2.h>
#include <ws2tcpip.h>

#include <windows.h>
#include <credentialprovider.h>
#include <ntsecapi.h>
#include <shlwapi.h>
#include <strsafe.h>

#include <atomic>
#include <ctime>
#include <functional>
#include <cstring>
#include <new>
#include <algorithm>
#include <string>
#include <vector>

#include "unlock_crypto.h"

// {B7C4E2D1-6A3F-4E59-9C1D-0D5A7E3F2B81}
static const CLSID CLSID_OmniDropUnlock = {
    0xb7c4e2d1, 0x6a3f, 0x4e59, {0x9c, 0x1d, 0x0d, 0x5a, 0x7e, 0x3f, 0x2b, 0x81}};

namespace {

std::atomic<long> g_refs{0};
HINSTANCE g_module = nullptr;

enum Field { kTile, kLabel, kStatus, kSubmit, kFields };

const CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR kDescriptors[kFields] = {
    {kTile, CPFT_TILE_IMAGE, const_cast<wchar_t*>(L"Bild"), {}},
    {kLabel, CPFT_LARGE_TEXT, const_cast<wchar_t*>(L"Lås upp med telefonen"), {}},
    {kStatus, CPFT_SMALL_TEXT, const_cast<wchar_t*>(L"Status"), {}},
    {kSubmit, CPFT_SUBMIT_BUTTON, const_cast<wchar_t*>(L"Lås upp"), {}},
};

std::wstring Widen(const std::string& s) {
  if (s.empty()) return std::wstring();
  const int n = MultiByteToWideChar(CP_UTF8, 0, s.data(),
                                    static_cast<int>(s.size()), nullptr, 0);
  std::wstring w(static_cast<size_t>(n), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                      w.data(), n);
  return w;
}

// "key":"value" in a flat JSON object (our own files and messages).
std::string JsonStr(const std::string& j, const char* key) {
  const std::string k = std::string("\"") + key + "\"";
  size_t p = j.find(k);
  if (p == std::string::npos) return std::string();
  p = j.find(':', p + k.size());
  if (p == std::string::npos) return std::string();
  p = j.find_first_not_of(" \t\r\n", p + 1);
  if (p == std::string::npos) return std::string();
  if (j[p] != '"') {
    const size_t e = j.find_first_of(",}", p);
    return j.substr(p, e == std::string::npos ? std::string::npos : e - p);
  }
  std::string out;
  for (size_t i = p + 1; i < j.size(); i++) {
    if (j[i] == '\\' && i + 1 < j.size()) {
      out += j[++i];
    } else if (j[i] == '"') {
      return out;
    } else {
      out += j[i];
    }
  }
  return std::string();
}

// ["a","b"] after "key".
std::vector<std::string> JsonList(const std::string& j, const char* key) {
  std::vector<std::string> out;
  const std::string k = std::string("\"") + key + "\"";
  size_t p = j.find(k);
  if (p == std::string::npos) return out;
  p = j.find('[', p);
  const size_t e = j.find(']', p);
  if (p == std::string::npos || e == std::string::npos) return out;
  size_t q = p;
  while ((q = j.find('"', q + 1)) != std::string::npos && q < e) {
    const size_t r = j.find('"', q + 1);
    if (r == std::string::npos || r > e) break;
    out.push_back(j.substr(q + 1, r - q - 1));
    q = r;
  }
  return out;
}

struct Config {
  std::string pc, name, rk, pw;
  std::wstring user, domain;
  std::vector<std::string> phones;
};

bool LoadConfig(Config* c) {
  wchar_t path[MAX_PATH];
  if (!ExpandEnvironmentStringsW(L"%ProgramData%\\OmniDrop\\unlock.json", path,
                                 MAX_PATH)) {
    return false;
  }
  HANDLE f = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, nullptr,
                         OPEN_EXISTING, 0, nullptr);
  if (f == INVALID_HANDLE_VALUE) return false;
  std::string j(16384, '\0');
  DWORD got = 0;
  ReadFile(f, j.data(), static_cast<DWORD>(j.size()), &got, nullptr);
  CloseHandle(f);
  j.resize(got);
  c->pc = JsonStr(j, "pc");
  c->name = JsonStr(j, "name");
  c->rk = JsonStr(j, "rk");
  c->pw = JsonStr(j, "pw");
  c->user = Widen(JsonStr(j, "user"));
  c->domain = Widen(JsonStr(j, "domain"));
  c->phones = JsonList(j, "phones");
  // Where the phone is now: kept up to date by the app, as its user (the
  // file above is for administrators only). A wrong address costs nothing:
  // only the phone holding the key can answer.
  if (ExpandEnvironmentStringsW(L"%ProgramData%\\OmniDrop\\unlock-phones.json",
                                path, MAX_PATH)) {
    HANDLE h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, nullptr,
                           OPEN_EXISTING, 0, nullptr);
    if (h != INVALID_HANDLE_VALUE) {
      std::string p(4096, '\0');
      DWORD n = 0;
      ReadFile(h, p.data(), static_cast<DWORD>(p.size()), &n, nullptr);
      CloseHandle(h);
      p.resize(n);
      for (const auto& ip : JsonList(p, "phones")) {
        if (c->phones.size() < 12 &&
            std::find(c->phones.begin(), c->phones.end(), ip) ==
                c->phones.end()) {
          c->phones.insert(c->phones.begin(), ip);
        }
      }
    }
  }
  return !c->pc.empty() && !c->rk.empty() && !c->pw.empty() &&
         !c->user.empty();
}

// Asks the phone; [keep] says whether to keep waiting. The password, or an
// empty string with [why].
std::wstring AskPhone(const Config& c, const std::atomic<bool>& keep,
                      std::wstring* why,
                      const std::function<std::vector<std::string>()>& extra) {
  using unlock::Bytes;
  WSADATA wsa;
  if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
    *why = L"Inget nätverk";
    return std::wstring();
  }
  std::wstring result;
  SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  do {
    if (s == INVALID_SOCKET) {
      *why = L"Inget nätverk";
      break;
    }
    BOOL yes = TRUE;
    setsockopt(s, SOL_SOCKET, SO_BROADCAST, reinterpret_cast<char*>(&yes),
               sizeof(yes));
    sockaddr_in any{};
    any.sin_family = AF_INET;
    bind(s, reinterpret_cast<sockaddr*>(&any), sizeof(any));

    Bytes nonce(16), rk;
    unlock::Ecdh ecdh;
    if (!unlock::Random(nonce.data(), nonce.size()) || !ecdh.ok() ||
        !unlock::FromBase64(c.rk, &rk)) {
      *why = L"Fel i nycklarna";
      break;
    }
    const std::string n64 = unlock::Base64(nonce);
    const std::string e64 = unlock::Base64(ecdh.PublicKey());
    Bytes mac;
    unlock::HmacSha256(rk, "unlock?|" + c.pc + "|" + n64 + "|" + e64, &mac);
    const std::string req = "{\"t\":\"unlock?\",\"v\":1,\"pc\":\"" + c.pc +
                            "\",\"name\":\"" + c.name + "\",\"n\":\"" + n64 +
                            "\",\"e\":\"" + e64 + "\",\"m\":\"" +
                            unlock::Base64(mac) + "\"}";
    std::vector<sockaddr_in> to;
    auto add = [&to](const char* ip) {
      sockaddr_in a{};
      a.sin_family = AF_INET;
      a.sin_port = htons(unlock::kPort);
      if (inet_pton(AF_INET, ip, &a.sin_addr) == 1) to.push_back(a);
    };
    for (const auto& ip : c.phones) add(ip.c_str());
    add("255.255.255.255");
    add("169.254.255.255");

    const ULONGLONG start = GetTickCount64();
    ULONGLONG sent_at = 0;
    while (keep) {
      const ULONGLONG now = GetTickCount64();
      if (now - start > 90000) {
        *why = L"Telefonen svarade inte. Är OmniDrop öppet på den?";
        break;
      }
      // Often at first: a phone waking from sleep may miss the first ones.
      if (now - sent_at > (now - start < 15000 ? 600u : 2500u)) {
        sent_at = now;
        for (const auto& a : to) {
          sendto(s, req.data(), static_cast<int>(req.size()), 0,
                 reinterpret_cast<const sockaddr*>(&a), sizeof(a));
        }
        // Phones that asked to be asked (see WakeListener).
        for (const auto& ip : extra()) {
          sockaddr_in a{};
          a.sin_family = AF_INET;
          a.sin_port = htons(unlock::kPort);
          if (inet_pton(AF_INET, ip.c_str(), &a.sin_addr) == 1) {
            sendto(s, req.data(), static_cast<int>(req.size()), 0,
                   reinterpret_cast<const sockaddr*>(&a), sizeof(a));
          }
        }
      }
      fd_set rd;
      FD_ZERO(&rd);
      FD_SET(s, &rd);
      timeval tv{0, 100000};
      if (select(0, &rd, nullptr, nullptr, &tv) <= 0) continue;
      char buf[4096];
      const int got = recvfrom(s, buf, sizeof(buf) - 1, 0, nullptr, nullptr);
      if (got <= 0) continue;
      const std::string ans(buf, static_cast<size_t>(got));
      if (JsonStr(ans, "t") != "unlock" || JsonStr(ans, "n") != n64) continue;
      if (JsonStr(ans, "ok") == "false") {
        *why = L"Nekad på telefonen";
        break;
      }
      Bytes peer, sealed, secret, key, k, pw, blob;
      if (!unlock::FromBase64(JsonStr(ans, "e"), &peer) ||
          !unlock::FromBase64(JsonStr(ans, "c"), &sealed) ||
          !ecdh.Agree(peer, &secret)) {
        continue;
      }
      secret.insert(secret.end(), nonce.begin(), nonce.end());
      unlock::Sha256(secret, &key);
      SecureZeroMemory(secret.data(), secret.size());
      if (!unlock::AesGcmOpen(key, sealed,
                              "omnidrop-unlock|" + c.pc + "|" + n64, &k)) {
        continue;  // not from the phone that holds the key
      }
      if (!unlock::FromBase64(c.pw, &blob) ||
          !unlock::AesGcmOpen(k, blob, "omnidrop-pw", &pw)) {
        SecureZeroMemory(k.data(), k.size());
        *why = L"Nyckeln passar inte (konfigurera om i OmniDrop)";
        break;
      }
      SecureZeroMemory(k.data(), k.size());
      result = Widen(std::string(pw.begin(), pw.end()));
      SecureZeroMemory(pw.data(), pw.size());
      break;
    }
    if (!keep && result.empty() && why->empty()) *why = L"Avbrutet";
  } while (false);
  if (s != INVALID_SOCKET) closesocket(s);
  WSACleanup();
  return result;
}

// When the mouse or keyboard was last used (changes when it is).
DWORD LastInput() {
  LASTINPUTINFO li{};
  li.cbSize = sizeof(li);
  return GetLastInputInfo(&li) ? li.dwTime : 0;
}

// KERB_INTERACTIVE_UNLOCK_LOGON in one block, pointers as offsets.
HRESULT PackLogon(CREDENTIAL_PROVIDER_USAGE_SCENARIO cpus,
                  const std::wstring& domain, const std::wstring& user,
                  const std::wstring& pass, BYTE** out, ULONG* size) {
  const USHORT cbD = static_cast<USHORT>(domain.size() * sizeof(wchar_t));
  const USHORT cbU = static_cast<USHORT>(user.size() * sizeof(wchar_t));
  const USHORT cbP = static_cast<USHORT>(pass.size() * sizeof(wchar_t));
  const ULONG cb = sizeof(KERB_INTERACTIVE_UNLOCK_LOGON) + cbD + cbU + cbP;
  auto* buf = static_cast<BYTE*>(CoTaskMemAlloc(cb));
  if (!buf) return E_OUTOFMEMORY;
  ZeroMemory(buf, cb);
  auto* kiul = reinterpret_cast<KERB_INTERACTIVE_UNLOCK_LOGON*>(buf);
  KERB_INTERACTIVE_LOGON* kil = &kiul->Logon;
  kil->MessageType = cpus == CPUS_UNLOCK_WORKSTATION
                         ? KerbWorkstationUnlockLogon
                         : KerbInteractiveLogon;
  BYTE* p = buf + sizeof(KERB_INTERACTIVE_UNLOCK_LOGON);
  auto put = [&](UNICODE_STRING* u, const std::wstring& s, USHORT n) {
    u->Length = n;
    u->MaximumLength = n;
    u->Buffer = reinterpret_cast<PWSTR>(p - buf);
    std::memcpy(p, s.data(), n);
    p += n;
  };
  put(&kil->LogonDomainName, domain, cbD);
  put(&kil->UserName, user, cbU);
  put(&kil->Password, pass, cbP);
  *out = buf;
  *size = cb;
  return S_OK;
}

HRESULT NegotiatePackage(ULONG* pkg) {
  HANDLE lsa = nullptr;
  if (LsaConnectUntrusted(&lsa) != 0) return E_FAIL;
  LSA_STRING name;
  name.Buffer = const_cast<PCHAR>("Negotiate");
  name.Length = static_cast<USHORT>(strlen(name.Buffer));
  name.MaximumLength = name.Length + 1;
  const NTSTATUS st = LsaLookupAuthenticationPackage(lsa, &name, pkg);
  LsaDeregisterLogonProcess(lsa);
  return st == 0 ? S_OK : E_FAIL;
}

HBITMAP TileImage() {
  BITMAPINFO bi{};
  bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
  bi.bmiHeader.biWidth = 192;
  bi.bmiHeader.biHeight = -192;
  bi.bmiHeader.biPlanes = 1;
  bi.bmiHeader.biBitCount = 32;
  bi.bmiHeader.biCompression = BI_RGB;
  void* bits = nullptr;
  HBITMAP bmp = CreateDIBSection(nullptr, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
  if (!bmp || !bits) return bmp;
  auto* px = static_cast<uint32_t*>(bits);
  for (int y = 0; y < 192; y++) {
    for (int x = 0; x < 192; x++) {
      // OmniDrop blue with a lighter phone shape in the middle.
      const bool phone = x > 66 && x < 126 && y > 36 && y < 156;
      const bool screen = x > 72 && x < 120 && y > 48 && y < 136;
      px[y * 192 + x] = screen ? 0xFF2B6CB0 : phone ? 0xFFEFF6FF : 0xFF3B82F6;
    }
  }
  return bmp;
}

class Provider;

class Credential : public ICredentialProviderCredential {
 public:
  explicit Credential(Provider* owner) : owner_(owner) { g_refs++; }
  ~Credential() {
    keep_ = false;
    if (worker_) {
      WaitForSingleObject(worker_, 5000);
      CloseHandle(worker_);
    }
    SecureZeroMemory(password_.data(), password_.size() * sizeof(wchar_t));
    g_refs--;
  }

  void Init(CREDENTIAL_PROVIDER_USAGE_SCENARIO cpus, const Config& c) {
    cpus_ = cpus;
    config_ = c;
  }

  bool Ready() const { return ready_; }

  // IUnknown
  IFACEMETHODIMP_(ULONG) AddRef() override { return ++refs_; }
  IFACEMETHODIMP_(ULONG) Release() override {
    const long r = --refs_;
    if (r == 0) delete this;
    return static_cast<ULONG>(r);
  }
  IFACEMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (!ppv) return E_INVALIDARG;
    if (riid == IID_IUnknown || riid == IID_ICredentialProviderCredential) {
      *ppv = static_cast<ICredentialProviderCredential*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  // ICredentialProviderCredential
  IFACEMETHODIMP Advise(ICredentialProviderCredentialEvents* e) override {
    if (events_) events_->Release();
    events_ = e;
    if (events_) events_->AddRef();
    return S_OK;
  }
  IFACEMETHODIMP UnAdvise() override {
    if (events_) events_->Release();
    events_ = nullptr;
    return S_OK;
  }
  IFACEMETHODIMP SetSelected(BOOL* autoLogon) override {
    *autoLogon = FALSE;
    Start();
    return S_OK;
  }
  // Another tile chosen: the phone may still answer, whichever is first.
  IFACEMETHODIMP SetDeselected() override { return S_OK; }
  IFACEMETHODIMP GetFieldState(DWORD id, CREDENTIAL_PROVIDER_FIELD_STATE* s,
                               CREDENTIAL_PROVIDER_FIELD_INTERACTIVE_STATE* is)
      override {
    if (id >= kFields || !s || !is) return E_INVALIDARG;
    *s = (id == kTile || id == kLabel) ? CPFS_DISPLAY_IN_BOTH
                                       : CPFS_DISPLAY_IN_SELECTED_TILE;
    *is = CPFIS_NONE;
    return S_OK;
  }
  IFACEMETHODIMP GetStringValue(DWORD id, PWSTR* out) override {
    if (!out) return E_INVALIDARG;
    if (id == kLabel) return SHStrDupW(L"Lås upp med telefonen", out);
    if (id == kStatus) return SHStrDupW(status_.c_str(), out);
    return E_INVALIDARG;
  }
  IFACEMETHODIMP GetBitmapValue(DWORD id, HBITMAP* out) override {
    if (id != kTile || !out) return E_INVALIDARG;
    *out = TileImage();
    return *out ? S_OK : E_FAIL;
  }
  IFACEMETHODIMP GetCheckboxValue(DWORD, BOOL*, PWSTR*) override {
    return E_NOTIMPL;
  }
  IFACEMETHODIMP GetSubmitButtonValue(DWORD id, DWORD* adjacent) override {
    if (id != kSubmit || !adjacent) return E_INVALIDARG;
    *adjacent = kStatus;
    return S_OK;
  }
  IFACEMETHODIMP GetComboBoxValueCount(DWORD, DWORD*, DWORD*) override {
    return E_NOTIMPL;
  }
  IFACEMETHODIMP GetComboBoxValueAt(DWORD, DWORD, PWSTR*) override {
    return E_NOTIMPL;
  }
  IFACEMETHODIMP SetStringValue(DWORD, PCWSTR) override { return E_NOTIMPL; }
  IFACEMETHODIMP SetCheckboxValue(DWORD, BOOL) override { return E_NOTIMPL; }
  IFACEMETHODIMP SetComboBoxSelectedValue(DWORD, DWORD) override {
    return E_NOTIMPL;
  }
  IFACEMETHODIMP CommandLinkClicked(DWORD) override { return E_NOTIMPL; }

  IFACEMETHODIMP GetSerialization(
      CREDENTIAL_PROVIDER_GET_SERIALIZATION_RESPONSE* r,
      CREDENTIAL_PROVIDER_CREDENTIAL_SERIALIZATION* cs, PWSTR* statusText,
      CREDENTIAL_PROVIDER_STATUS_ICON* icon) override;
  IFACEMETHODIMP ReportResult(NTSTATUS st, NTSTATUS,
                              PWSTR* statusText,
                              CREDENTIAL_PROVIDER_STATUS_ICON* icon) override {
    *statusText = nullptr;
    *icon = CPSI_NONE;
    if (st != 0) {
      // The stored password no longer works (changed in Windows).
      SecureZeroMemory(password_.data(), password_.size() * sizeof(wchar_t));
      password_.clear();
      ready_ = false;
      SHStrDupW(L"Lösenordet fungerade inte. Har det ändrats? Konfigurera om "
                L"i OmniDrop.",
                statusText);
      *icon = CPSI_ERROR;
    }
    return S_OK;
  }

  void Start();
  // A phone asked to be asked (from [ip]): ask it now, there.
  void Wake(const std::string& ip) {
    AcquireSRWLockExclusive(&woke_lock_);
    if (std::find(woke_.begin(), woke_.end(), ip) == woke_.end()) {
      woke_.push_back(ip);
    }
    ReleaseSRWLockExclusive(&woke_lock_);
    again_ = true;
    Start();
  }
  std::vector<std::string> Woke() {
    AcquireSRWLockShared(&woke_lock_);
    auto v = woke_;
    ReleaseSRWLockShared(&woke_lock_);
    return v;
  }
  const Config& config() const { return config_; }
  // The sign-in screen goes away.
  void Cancel() { keep_ = false; }

 private:
  static DWORD WINAPI Work(void* p);
  void SetStatus(const std::wstring& s) {
    status_ = s;
    if (events_) events_->SetFieldString(this, kStatus, status_.c_str());
  }

  std::atomic<long> refs_{1};
  Provider* owner_;
  CREDENTIAL_PROVIDER_USAGE_SCENARIO cpus_ = CPUS_LOGON;
  Config config_;
  ICredentialProviderCredentialEvents* events_ = nullptr;
  std::wstring status_ = L"Välj för att fråga telefonen";
  std::wstring password_;
  std::atomic<bool> keep_{false};
  std::atomic<bool> ready_{false};
  std::atomic<bool> busy_{false};
  std::atomic<bool> again_{false};  // "Lås upp" pressed while waiting
  HANDLE worker_ = nullptr;
  SRWLOCK woke_lock_ = SRWLOCK_INIT;
  std::vector<std::string> woke_;
};

class Provider : public ICredentialProvider {
 public:
  Provider() { g_refs++; }
  ~Provider() {
    StopListening();
    if (cred_) {
      cred_->Cancel();
      cred_->Release();
    }
    if (events_) events_->Release();
    g_refs--;
  }

  // The phone approved: Windows asks for the credential right away.
  void Approved() {
    ICredentialProviderEvents* e = nullptr;
    UINT_PTR ctx = 0;
    AcquireSRWLockExclusive(&lock_);
    e = events_;
    ctx = context_;
    if (e) e->AddRef();
    ReleaseSRWLockExclusive(&lock_);
    if (e) {
      e->CredentialsChanged(ctx);
      e->Release();
    }
  }

  IFACEMETHODIMP_(ULONG) AddRef() override { return ++refs_; }
  IFACEMETHODIMP_(ULONG) Release() override {
    const long r = --refs_;
    if (r == 0) delete this;
    return static_cast<ULONG>(r);
  }
  IFACEMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (!ppv) return E_INVALIDARG;
    if (riid == IID_IUnknown || riid == IID_ICredentialProvider) {
      *ppv = static_cast<ICredentialProvider*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  IFACEMETHODIMP SetUsageScenario(CREDENTIAL_PROVIDER_USAGE_SCENARIO cpus,
                                  DWORD) override {
    if (cpus != CPUS_LOGON && cpus != CPUS_UNLOCK_WORKSTATION) return E_NOTIMPL;
    Config c;
    // Not set up (or the file is gone): no tile at all.
    if (!LoadConfig(&c)) return E_NOTIMPL;
    cred_ = new (std::nothrow) Credential(this);
    if (!cred_) return E_OUTOFMEMORY;
    cred_->Init(cpus, c);
    return S_OK;
  }
  IFACEMETHODIMP SetSerialization(
      const CREDENTIAL_PROVIDER_CREDENTIAL_SERIALIZATION*) override {
    return E_NOTIMPL;
  }
  IFACEMETHODIMP Advise(ICredentialProviderEvents* e, UINT_PTR ctx) override {
    SetEvents(e, ctx);
    // The sign-in screen is here: ask the phone at once.
    if (cred_) {
      cred_->Start();
      StartListening();
    }
    return S_OK;
  }
  IFACEMETHODIMP UnAdvise() override {
    StopListening();
    if (cred_) cred_->Cancel();
    SetEvents(nullptr, 0);
    return S_OK;
  }
  IFACEMETHODIMP GetFieldDescriptorCount(DWORD* n) override {
    *n = kFields;
    return S_OK;
  }
  IFACEMETHODIMP GetFieldDescriptorAt(
      DWORD i, CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR** out) override {
    if (i >= kFields || !out) return E_INVALIDARG;
    auto* d = static_cast<CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR*>(
        CoTaskMemAlloc(sizeof(CREDENTIAL_PROVIDER_FIELD_DESCRIPTOR)));
    if (!d) return E_OUTOFMEMORY;
    *d = kDescriptors[i];
    if (FAILED(SHStrDupW(kDescriptors[i].pszLabel, &d->pszLabel))) {
      CoTaskMemFree(d);
      return E_OUTOFMEMORY;
    }
    *out = d;
    return S_OK;
  }
  IFACEMETHODIMP GetCredentialCount(DWORD* count, DWORD* def,
                                    BOOL* autoLogon) override {
    *count = cred_ ? 1 : 0;
    *def = CREDENTIAL_PROVIDER_NO_DEFAULT;
    *autoLogon = FALSE;
    if (cred_ && cred_->Ready()) {
      *def = 0;
      *autoLogon = TRUE;  // approved on the phone: sign in now
    }
    return S_OK;
  }
  IFACEMETHODIMP GetCredentialAt(DWORD i,
                                 ICredentialProviderCredential** out) override {
    if (i != 0 || !cred_ || !out) return E_INVALIDARG;
    return cred_->QueryInterface(IID_ICredentialProviderCredential,
                                 reinterpret_cast<void**>(out));
  }

 private:
  void SetEvents(ICredentialProviderEvents* e, UINT_PTR ctx) {
    if (e) e->AddRef();
    AcquireSRWLockExclusive(&lock_);
    ICredentialProviderEvents* old = events_;
    events_ = e;
    context_ = ctx;
    ReleaseSRWLockExclusive(&lock_);
    if (old) old->Release();
  }

  // "unlock!" from the phone (see unlock_crypto.h): ask it right away.
  void StartListening() {
    if (listener_) return;
    listening_ = true;
    AddRef();
    listener_ = CreateThread(nullptr, 0, &Provider::Listen, this, 0, nullptr);
    if (!listener_) Release();
  }
  void StopListening() {
    listening_ = false;
    if (listener_) {
      WaitForSingleObject(listener_, 3000);
      CloseHandle(listener_);
      listener_ = nullptr;
    }
  }
  static DWORD WINAPI Listen(void* p) {
    auto* self = static_cast<Provider*>(p);
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa) == 0) {
      SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
      sockaddr_in me{};
      me.sin_family = AF_INET;
      me.sin_port = htons(unlock::kWakePort);
      if (s != INVALID_SOCKET &&
          bind(s, reinterpret_cast<sockaddr*>(&me), sizeof(me)) == 0) {
        unlock::WakeGuard guard;
        while (self->listening_) {
          fd_set rd;
          FD_ZERO(&rd);
          FD_SET(s, &rd);
          timeval tv{0, 300000};
          if (select(0, &rd, nullptr, nullptr, &tv) <= 0) continue;
          char buf[2048];
          sockaddr_in from{};
          int fl = sizeof(from);
          const int got = recvfrom(s, buf, sizeof(buf), 0,
                                   reinterpret_cast<sockaddr*>(&from), &fl);
          if (got <= 0 || !self->cred_) continue;
          const std::string msg(buf, static_cast<size_t>(got));
          const Config& c = self->cred_->config();
          unlock::Bytes rk;
          if (!unlock::FromBase64(c.rk, &rk)) continue;
          if (!guard.Accept(msg, c.pc, rk, ntohl(from.sin_addr.s_addr),
                            GetTickCount64() / 1000,
                            static_cast<long long>(time(nullptr)))) {
            continue;
          }
          char ip[INET_ADDRSTRLEN] = {};
          inet_ntop(AF_INET, &from.sin_addr, ip, sizeof(ip));
          self->cred_->Wake(ip);
        }
      }
      if (s != INVALID_SOCKET) closesocket(s);
      WSACleanup();
    }
    self->Release();
    return 0;
  }

  std::atomic<bool> listening_{false};
  HANDLE listener_ = nullptr;
  std::atomic<long> refs_{1};
  SRWLOCK lock_ = SRWLOCK_INIT;
  Credential* cred_ = nullptr;
  ICredentialProviderEvents* events_ = nullptr;
  UINT_PTR context_ = 0;
};

void Credential::Start() {
  if (ready_) return;
  keep_ = true;
  if (busy_.exchange(true)) {
    again_ = true;
    return;
  }
  SetStatus(L"Bekräfta med fingret på telefonen…");
  if (worker_) {
    CloseHandle(worker_);
    worker_ = nullptr;
  }
  AddRef();
  owner_->AddRef();
  worker_ = CreateThread(nullptr, 0, &Credential::Work, this, 0, nullptr);
  if (!worker_) {
    owner_->Release();
    Release();
    busy_ = false;
    SetStatus(L"Kunde inte starta");
  }
}

DWORD WINAPI Credential::Work(void* p) {
  auto* self = static_cast<Credential*>(p);
  std::wstring why, pw;
  while (self->keep_) {
    why.clear();
    self->again_ = false;
    pw = AskPhone(self->config_, self->keep_, &why,
                  [self] { return self->Woke(); });
    if (!pw.empty() || !self->keep_) break;
    // Declined, or nobody there: asked again when someone comes back to
    // this PC (mouse or keys after a while of nothing), or on the button.
    self->SetStatus(why + L" – frågar igen när datorn används");
    const ULONGLONG ended = GetTickCount64();
    DWORD last = LastInput();
    ULONGLONG quiet_from = GetTickCount64();
    while (self->keep_ && !self->again_) {
      Sleep(200);
      const DWORD now = LastInput();
      const ULONGLONG t = GetTickCount64();
      if (now != last) {
        last = now;
        if (t - quiet_from > 5000 && t - ended > 5000) break;
        quiet_from = t;
      }
    }
    self->SetStatus(L"Bekräfta med fingret på telefonen…");
  }
  if (!pw.empty()) {
    self->password_ = pw;
    SecureZeroMemory(pw.data(), pw.size() * sizeof(wchar_t));
    self->ready_ = true;
    self->SetStatus(L"Godkänt – loggar in…");
    self->owner_->Approved();
  }
  self->busy_ = false;
  // Shown again just as this was ending.
  if (self->keep_ && !self->ready_) self->Start();
  Provider* owner = self->owner_;
  self->Release();
  owner->Release();
  return 0;
}

IFACEMETHODIMP Credential::GetSerialization(
    CREDENTIAL_PROVIDER_GET_SERIALIZATION_RESPONSE* r,
    CREDENTIAL_PROVIDER_CREDENTIAL_SERIALIZATION* cs, PWSTR* statusText,
    CREDENTIAL_PROVIDER_STATUS_ICON* icon) {
  *r = CPGSR_NO_CREDENTIAL_NOT_FINISHED;
  *statusText = nullptr;
  *icon = CPSI_NONE;
  ZeroMemory(cs, sizeof(*cs));
  if (!ready_) {
    Start();  // "Lås upp" pressed: ask (again)
    return S_OK;
  }
  ULONG pkg = 0;
  HRESULT hr = NegotiatePackage(&pkg);
  BYTE* buf = nullptr;
  ULONG size = 0;
  if (SUCCEEDED(hr)) {
    hr = PackLogon(cpus_, config_.domain, config_.user, password_, &buf, &size);
  }
  // Used once: asked again next time.
  SecureZeroMemory(password_.data(), password_.size() * sizeof(wchar_t));
  password_.clear();
  ready_ = false;
  if (FAILED(hr)) {
    SHStrDupW(L"Kunde inte logga in", statusText);
    *icon = CPSI_ERROR;
    return S_OK;
  }
  cs->ulAuthenticationPackage = pkg;
  cs->clsidCredentialProvider = CLSID_OmniDropUnlock;
  cs->rgbSerialization = buf;
  cs->cbSerialization = size;
  *r = CPGSR_RETURN_CREDENTIAL_FINISHED;
  return S_OK;
}

class Factory : public IClassFactory {
 public:
  IFACEMETHODIMP_(ULONG) AddRef() override { return 2; }
  IFACEMETHODIMP_(ULONG) Release() override { return 1; }
  IFACEMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (riid == IID_IUnknown || riid == IID_IClassFactory) {
      *ppv = static_cast<IClassFactory*>(this);
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }
  IFACEMETHODIMP CreateInstance(IUnknown* outer, REFIID riid,
                                void** ppv) override {
    if (outer) return CLASS_E_NOAGGREGATION;
    auto* p = new (std::nothrow) Provider();
    if (!p) return E_OUTOFMEMORY;
    const HRESULT hr = p->QueryInterface(riid, ppv);
    p->Release();
    return hr;
  }
  IFACEMETHODIMP LockServer(BOOL lock) override {
    if (lock) {
      g_refs++;
    } else {
      g_refs--;
    }
    return S_OK;
  }
};

Factory g_factory;

}  // namespace

extern "C" BOOL WINAPI DllMain(HINSTANCE h, DWORD reason, void*) {
  if (reason == DLL_PROCESS_ATTACH) {
    g_module = h;
    DisableThreadLibraryCalls(h);
  }
  return TRUE;
}

extern "C" HRESULT __stdcall DllCanUnloadNow() {
  return g_refs == 0 ? S_OK : S_FALSE;
}

extern "C" HRESULT __stdcall DllGetClassObject(REFCLSID clsid, REFIID riid,
                                               void** ppv) {
  if (clsid != CLSID_OmniDropUnlock) return CLASS_E_CLASSNOTAVAILABLE;
  return g_factory.QueryInterface(riid, ppv);
}
