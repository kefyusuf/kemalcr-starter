require "base64"
require "crypto/subtle"
require "openssl/cipher"
require "openssl/hmac"

module KemalcrStarter
  module Infrastructure
    module Crypto
      # AES-256-CBC with HMAC-SHA256 over the ciphertext (encrypt-then-MAC). Crystal's OpenSSL binding does not
      # expose GCM tags. The context is authenticated, so a value cannot be moved to another record.
      class ResponseCipher
        VERSION  = "v1"
        IV_SIZE  = 16
        MAC_SIZE = 32

        def initialize(secret : String)
          @encryption_key = OpenSSL::HMAC.digest(OpenSSL::Algorithm::SHA256, secret, "idempotency-response:#{VERSION}:encrypt")
          @mac_key = OpenSSL::HMAC.digest(OpenSSL::Algorithm::SHA256, secret, "idempotency-response:#{VERSION}:mac")
        end

        def encrypt(plaintext : String, context : String) : String
          cipher = OpenSSL::Cipher.new("aes-256-cbc")
          cipher.encrypt
          cipher.key = @encryption_key
          iv = cipher.random_iv
          output = IO::Memory.new
          output.write(iv)
          output.write(cipher.update(plaintext)) unless plaintext.empty?
          output.write(cipher.final)
          sealed = output.to_slice
          "#{VERSION}:#{Base64.strict_encode(mac(sealed, context))}:#{Base64.strict_encode(sealed)}"
        end

        # Returns nil when the value was changed, belongs to another record or was sealed with another secret.
        def decrypt(value : String, context : String) : String?
          version, _, rest = value.partition(':')
          encoded_mac, _, encoded = rest.partition(':')
          return nil unless version == VERSION

          sealed = Base64.decode(encoded)
          expected = Base64.decode(encoded_mac)
          return nil if sealed.size <= IV_SIZE || expected.size != MAC_SIZE
          return nil unless ::Crypto::Subtle.constant_time_compare(expected, mac(sealed, context))

          cipher = OpenSSL::Cipher.new("aes-256-cbc")
          cipher.decrypt
          cipher.key = @encryption_key
          cipher.iv = sealed[0, IV_SIZE]
          output = IO::Memory.new
          output.write(cipher.update(sealed[IV_SIZE..]))
          output.write(cipher.final)
          output.to_s
        rescue Base64::Error | OpenSSL::Cipher::Error
          nil
        end

        private def mac(sealed : Bytes, context : String) : Bytes
          message = IO::Memory.new
          message << VERSION << ':' << context << '\0'
          message.write(sealed)
          OpenSSL::HMAC.digest(OpenSSL::Algorithm::SHA256, @mac_key, message.to_slice)
        end
      end
    end
  end
end
