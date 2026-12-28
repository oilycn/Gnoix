#pragma once

#include <apple_auth/client_export.h>
#include <apple_auth/core.hpp>

#include <cstdint>
#include <filesystem>
#include <memory>
#include <optional>
#include <string_view>
#include <vector>

namespace apple_auth {

struct FairPlaySinfRecipe {
    Block content_key{};
    Block inner_iv{};
    Bytes rights;

    APPLE_AUTH_CLIENT_EXPORT FairPlaySinfRecipe();
    APPLE_AUTH_CLIENT_EXPORT ~FairPlaySinfRecipe();
    APPLE_AUTH_CLIENT_EXPORT FairPlaySinfRecipe(FairPlaySinfRecipe&&) noexcept;
    APPLE_AUTH_CLIENT_EXPORT FairPlaySinfRecipe& operator=(FairPlaySinfRecipe&&) noexcept;
    FairPlaySinfRecipe(const FairPlaySinfRecipe&) = delete;
    FairPlaySinfRecipe& operator=(const FairPlaySinfRecipe&) = delete;
};

// Account/device FairPlay state. One enrollment may open licenses from both
// the iOS App Store and TestFlight; each SINF still yields its own content key.
class FairPlayEnrollment {
  public:
    APPLE_AUTH_CLIENT_EXPORT explicit FairPlayEnrollment(std::uint32_t user);
    APPLE_AUTH_CLIENT_EXPORT ~FairPlayEnrollment();
    APPLE_AUTH_CLIENT_EXPORT FairPlayEnrollment(FairPlayEnrollment&&) noexcept;
    APPLE_AUTH_CLIENT_EXPORT FairPlayEnrollment& operator=(FairPlayEnrollment&&) noexcept;
    FairPlayEnrollment(const FairPlayEnrollment&) = delete;
    FairPlayEnrollment& operator=(const FairPlayEnrollment&) = delete;

    // Adds an identity-table model key. This is primarily an import boundary;
    // normal clients obtain the equivalent records from an authorization keybag.
    APPLE_AUTH_CLIENT_EXPORT void add_model_key(std::uint32_t key_id, ByteView key);
    APPLE_AUTH_CLIENT_EXPORT FairPlayEnrollment clone() const;
    APPLE_AUTH_CLIENT_EXPORT std::uint32_t user() const noexcept;
    APPLE_AUTH_CLIENT_EXPORT Block content_key(ByteView sinf) const;
    APPLE_AUTH_CLIENT_EXPORT FairPlaySinfRecipe extract_recipe(ByteView sinf) const;
    APPLE_AUTH_CLIENT_EXPORT Bytes
    synthesize_sinf(const FairPlaySinfRecipe& recipe,
                    std::uint64_t target_dsid,
                    std::uint32_t key_id,
                    std::string_view owner_name = "apple-auth") const;

  private:
    friend class FairPlayAccount;
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

// Reusable FairPlay identity for one Apple account. The DSID and enrollment
// stay together, while the newest imported model key is selected by default.
class FairPlayAccount {
  public:
    // Imports every type-110 model key from an authenticated machine-
    // authorization keybag. The logical payload must come from the exact
    // kbSync packet used for that authorization request.
    APPLE_AUTH_CLIENT_EXPORT static FairPlayAccount
    from_keybag(std::uint64_t dsid, ByteView keybag, ByteView kbsync_logical, ByteView hardware6);
    APPLE_AUTH_CLIENT_EXPORT FairPlayAccount(std::uint64_t dsid, std::uint32_t user);
    APPLE_AUTH_CLIENT_EXPORT ~FairPlayAccount();
    APPLE_AUTH_CLIENT_EXPORT FairPlayAccount(FairPlayAccount&&) noexcept;
    APPLE_AUTH_CLIENT_EXPORT FairPlayAccount& operator=(FairPlayAccount&&) noexcept;
    FairPlayAccount(const FairPlayAccount&) = delete;
    FairPlayAccount& operator=(const FairPlayAccount&) = delete;

    // preferred overrides automatic selection; otherwise the greatest key id
    // is used, which follows FairPlay model-key generation numbering.
    APPLE_AUTH_CLIENT_EXPORT void
    add_model_key(std::uint32_t key_id, ByteView key, bool preferred = false);
    APPLE_AUTH_CLIENT_EXPORT void set_preferred_key(std::uint32_t key_id);
    APPLE_AUTH_CLIENT_EXPORT FairPlayAccount clone() const;
    APPLE_AUTH_CLIENT_EXPORT std::uint64_t dsid() const noexcept;
    APPLE_AUTH_CLIENT_EXPORT std::uint32_t user() const noexcept;
    APPLE_AUTH_CLIENT_EXPORT std::vector<std::uint32_t> key_ids() const;
    APPLE_AUTH_CLIENT_EXPORT std::uint32_t preferred_key_id() const;
    APPLE_AUTH_CLIENT_EXPORT const FairPlayEnrollment& enrollment() const noexcept;
    APPLE_AUTH_CLIENT_EXPORT Bytes
    serialize(std::optional<ByteView> encryption_key = std::nullopt) const;
    APPLE_AUTH_CLIENT_EXPORT static FairPlayAccount
    deserialize(ByteView data, std::optional<ByteView> encryption_key = std::nullopt);
    APPLE_AUTH_CLIENT_EXPORT void save(const std::filesystem::path& file,
                                       std::optional<ByteView> encryption_key = std::nullopt) const;
    APPLE_AUTH_CLIENT_EXPORT static FairPlayAccount
    load(const std::filesystem::path& file, std::optional<ByteView> encryption_key = std::nullopt);

  private:
    std::uint64_t dsid_{};
    FairPlayEnrollment enrollment_;
    std::vector<std::uint32_t> key_ids_;
    std::optional<std::uint32_t> preferred_key_id_;
};

struct FairPlayDecryptResult {
    std::size_t members{};
    std::size_t binaries{};
    std::size_t pages{};
};

struct FairPlaySignaturePreservation {
    std::size_t binaries{};
    std::size_t signed_binaries{};
};

struct FairPlayRebindResult {
    std::size_t sinfs{};
    FairPlaySignaturePreservation signatures;
};

// Rewraps every embedded SINF for another enrolled account without modifying
// encrypted executables or their Apple signatures.
APPLE_AUTH_CLIENT_EXPORT FairPlayRebindResult
rebind_fairplay_ipa(const std::filesystem::path& source,
                    const std::filesystem::path& destination,
                    const FairPlayEnrollment& source_enrollment,
                    std::uint64_t target_dsid,
                    const FairPlayEnrollment& target_enrollment,
                    std::uint32_t target_key_id);

// Verifies that executable members and their embedded Apple code-signature
// blobs are byte-identical between an original and a personalized IPA.
APPLE_AUTH_CLIENT_EXPORT FairPlaySignaturePreservation verify_fairplay_signature_preservation(
    const std::filesystem::path& original, const std::filesystem::path& personalized);

// Decrypts every supported FairPlay-encrypted Mach-O in an IPA and writes a
// new archive. The destination must not exist and is published atomically.
APPLE_AUTH_CLIENT_EXPORT FairPlayDecryptResult
decrypt_fairplay_ipa(const std::filesystem::path& source,
                     const std::filesystem::path& destination,
                     const FairPlayEnrollment& enrollment,
                     ByteView fallback_sinf = {});

} // namespace apple_auth
