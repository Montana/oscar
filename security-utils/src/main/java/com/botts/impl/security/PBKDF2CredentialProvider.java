package com.botts.impl.security;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;

import org.eclipse.jetty.util.security.Credential;
import org.eclipse.jetty.util.security.CredentialProvider;

/**
 * Jetty {@link CredentialProvider} and CLI password encoder for
 * {@code PBKDF2WithHmacSHA256:<iterations>:<salt>:<hash>} credentials.
 */
public class PBKDF2CredentialProvider implements CredentialProvider {
	private int iterations = PBKDF2Credential.DEFAULT_ITERATIONS;

	public PBKDF2CredentialProvider() {
	}

	public int getIterations() {
		return iterations;
	}

	public void setIterations(int iterations) {
		this.iterations = iterations;
	}

	@Override
	public Credential getCredential(String credential) {
		if (credential == null || !credential.startsWith(PBKDF2Credential.PREFIX)) {
			return null;
		}
		return PBKDF2Credential.fromEncodedOrReject(credential);
	}

	@Override
	public String getPrefix() {
		return PBKDF2Credential.PREFIX;
	}

	public static void main(String[] args) throws IOException, GeneralSecurityException {
		String password;
		int iterations = PBKDF2Credential.DEFAULT_ITERATIONS;
		if (args.length > 0) {
			iterations = Integer.parseInt(args[0]);
		}
		if (args.length > 1) {
			password = args[1];
		} else {
			try (BufferedReader bufferedReader = new BufferedReader(
					new InputStreamReader(System.in, StandardCharsets.UTF_8))) {
				password = bufferedReader.readLine();
			}
		}
		if (password == null || password.isEmpty()) {
			System.err.println("ERROR: password input must not be empty");
			System.exit(1);
		}
		PBKDF2Credential credential = PBKDF2Credential.fromPassword(password, iterations);
		System.out.println(credential.toString());
	}
}
