defmodule AttestoMCP.Server.TestCert do
  @moduledoc false

  @doc """
  Generates a self-signed DER X.509 certificate using a modern P-256 key and
  SHA-256 signature (`ecdsa-with-SHA256`), compatible with strict OpenSSL
  security levels that reject SHA-1 or weak default curves.
  """
  @spec self_signed_cert_der() :: binary()
  def self_signed_cert_der do
    %{cert: der} =
      :public_key.pkix_test_root_cert(~c"attesto-mcp-test",
        key: {:namedCurve, :secp256r1},
        digest: :sha256
      )

    der
  end
end
