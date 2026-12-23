require "../../spec_helper"

describe KemalcrStarter::Infrastructure::Crypto::ResponseCipher do
  cipher = KemalcrStarter::Infrastructure::Crypto::ResponseCipher.new("test-secret")

  it "round trips text for the same context" do
    ["", "{}", %({"name":"Çiğdem"}), "x" * 5000].each do |text|
      cipher.decrypt(cipher.encrypt(text, "idem_1"), "idem_1").should eq text
    end
  end

  it "produces a different value each time" do
    cipher.encrypt("same", "idem_1").should_not eq cipher.encrypt("same", "idem_1")
  end

  it "rejects another context, another secret, changed values and plaintext" do
    sealed = cipher.encrypt("secret", "idem_1")
    changed = sealed.sub(sealed[-6], sealed[-6] == 'A' ? 'B' : 'A')
    cipher.decrypt(sealed, "idem_2").should be_nil
    KemalcrStarter::Infrastructure::Crypto::ResponseCipher.new("other").decrypt(sealed, "idem_1").should be_nil
    cipher.decrypt(changed, "idem_1").should be_nil
    [%({"secret":"plain"}), "", "v1:", "v1:!!:!!", "v2:#{sealed[3..]}"].each { |value| cipher.decrypt(value, "idem_1").should be_nil }
  end
end
