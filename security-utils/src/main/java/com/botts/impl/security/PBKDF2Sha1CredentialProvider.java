package com.botts.impl.security;

import org.eclipse.jetty.util.security.Credential;
import org.eclipse.jetty.util.security.CredentialProvider;

/**
 * Verify-only Jetty {@link CredentialProvider} for legacy
 * {@code PBKDF2WithHmacSHA1:<strength>:<salt>:<hash>} credentials so existing
 * deployments continue authenticating seamlessly while new hashes use PBKDF2-HMAC-SHA256.
 */
public class PBKDF2Sha1CredentialProvider implements CredentialProvider {

	@Override
	public Credential getCredential(String credential) {
		if (credential == null || !credential.startsWith(PBKDF2Credential.LEGACY_PREFIX)) {
			return null;
		}
		return PBKDF2Credential.fromEncodedOrReject(credential);
	}

	@Override
	public String getPrefix() {
		return PBKDF2Credential.LEGACY_PREFIX;
	}
}
