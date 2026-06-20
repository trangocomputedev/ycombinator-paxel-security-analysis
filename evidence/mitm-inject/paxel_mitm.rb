# Loaded via RUBYOPT=-r/mitm/paxel_mitm.rb
# Injects mitmproxy CA into every Ruby SSL path.
#
# Two layers:
#  1. DEFAULT_CERT_STORE — built once at openssl gem load time, used by Net::HTTP
#     via SSLContext#set_params when no explicit cert_store is given.
#  2. set_default_paths prepend — covers code that creates its own Store + calls
#     set_default_paths (Faraday, custom clients).
require "openssl"

MITM_CA_PEM_PATH = "/mitm/mitmproxy-ca.pem"

if File.exist?(MITM_CA_PEM_PATH)
  MITM_CA_CERT_PEM = File.read(MITM_CA_PEM_PATH).freeze
  MITM_CA_CERT     = OpenSSL::X509::Certificate.new(MITM_CA_CERT_PEM).freeze

  # Layer 1: patch the shared DEFAULT_CERT_STORE that openssl already built
  if defined?(OpenSSL::SSL::SSLContext::DEFAULT_CERT_STORE)
    begin
      OpenSSL::SSL::SSLContext::DEFAULT_CERT_STORE.add_cert(MITM_CA_CERT)
    rescue OpenSSL::X509::StoreError
      # already present
    end
  end

  # Layer 2: patch any future Store that calls set_default_paths
  OpenSSL::X509::Store.prepend(Module.new do
    def set_default_paths
      super
      begin
        add_cert(MITM_CA_CERT)
      rescue OpenSSL::X509::StoreError
        # already present
      end
    end
  end)
end
