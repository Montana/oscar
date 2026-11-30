package com.botts.impl.security;

import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Base64;

import javax.crypto.SecretKeyFactory;
import javax.crypto.spec.PBEKeySpec;

import org.eclipse.jetty.util.security.Credential;
import org.eclipse.jetty.util.security.Password;

/**
 * Represents a password that has been hashed using PBKDF2-HMAC-SHA256 (310,000 iterations,
 * 256-bit derived key, 16-byte random salt) while retaining transparent verification of
 * legacy PBKDF2-HMAC-SHA1 hashes ({@code PBKDF2WithHmacSHA1:<log2-strength>:<salt>:<hash>})
 * for zero-downtime migration.
 */
public class PBKDF2Credential extends Credential {
	private static final long serialVersionUID = 2L;

	/**
	 * Default PBKDF2-HMAC-SHA256 iteration count (aligned with OWASP / OSCAR DEPLOYMENT.md).
	 */
	public static final int DEFAULT_ITERATIONS = 310_000;

	/**
	 * Lower and upper bounds on PBKDF2-HMAC-SHA256 iteration counts to reject weak hashes
	 * and prevent CPU denial-of-service from crafted credentials.
	 */
	public static final int MIN_ITERATIONS = 10_000;
	public static final int MAX_ITERATIONS = 2_000_000;

	/**
	 * Legacy log2 iteration strength bounds for PBKDF2WithHmacSHA1 hashes.
	 */
	public static final int DEFAULT_STRENGTH = 16;
	public static final int LEGACY_MIN_STRENGTH = 10;
	public static final int LEGACY_MAX_STRENGTH = 24;

	/**
	 * Derived key length in bits for newly generated PBKDF2WithHmacSHA256 hashes (32 bytes).
	 */
	public static final int HASH_BITS = 256;

	/**
	 * Random salt length in bytes.
	 */
	public static final int SALT_LENGTH = 16;

	/**
	 * Separator character between encoded credential components.
	 */
	public static final char SEPARATOR = ':';

	/**
	 * Primary PBKDF2 algorithm and Jetty credential prefix.
	 */
	public static final String ALGORITHM = "PBKDF2WithHmacSHA256";
	public static final String PREFIX = ALGORITHM + SEPARATOR;

	/**
	 * Legacy PBKDF2-HMAC-SHA1 algorithm and Jetty credential prefix (verify-only).
	 */
	public static final String LEGACY_ALGORITHM = "PBKDF2WithHmacSHA1";
	public static final String LEGACY_PREFIX = LEGACY_ALGORITHM + SEPARATOR;

	private static final Credential REJECT_ALL = new Credential() {
		private static final long serialVersionUID = 1L;

		@Override
		public boolean check(Object credentials) {
			return false;
		}
	};

	private final String stringifiedCredential;
	private final String algorithm;
	private final byte[] salt;
	private final byte[] hash;
	private final int iterations;

	private PBKDF2Credential(String stringifiedCredential, String algorithm, byte[] salt, byte[] hash, int iterations) {
		this.stringifiedCredential = stringifiedCredential;
		this.algorithm = algorithm;
		this.salt = salt;
		this.hash = hash;
		this.iterations = iterations;
	}

	/**
	 * Parses a {@code PBKDF2WithHmacSHA256:<iterations>:<salt>:<hash>} or legacy
	 * {@code PBKDF2WithHmacSHA1:<strength>:<salt>:<hash>} credential string.
	 */
	public static PBKDF2Credential fromEncoded(String stringifiedCredential) {
		if (stringifiedCredential == null) {
			throw new IllegalArgumentException("Credential string must not be null");
		}
		final String algorithm;
		final boolean isLegacySha1;
		final String remainder;
		if (stringifiedCredential.startsWith(PREFIX)) {
			algorithm = ALGORITHM;
			isLegacySha1 = false;
			remainder = stringifiedCredential.substring(PREFIX.length());
		} else if (stringifiedCredential.startsWith(LEGACY_PREFIX)) {
			algorithm = LEGACY_ALGORITHM;
			isLegacySha1 = true;
			remainder = stringifiedCredential.substring(LEGACY_PREFIX.length());
		} else {
			throw new IllegalArgumentException("Unsupported PBKDF2 credential prefix");
		}

		int firstSep = remainder.indexOf(SEPARATOR);
		if (firstSep <= 0) {
			throw new IllegalArgumentException("Malformed PBKDF2 credential");
		}
		String paramString = remainder.substring(0, firstSep);
		String saltHashString = remainder.substring(firstSep + 1);
		int secondSep = saltHashString.indexOf(SEPARATOR);
		if (secondSep <= 0 || saltHashString.indexOf(SEPARATOR, secondSep + 1) >= 0) {
			throw new IllegalArgumentException("Malformed PBKDF2 credential");
		}
		String saltString = saltHashString.substring(0, secondSep);
		String hashString = saltHashString.substring(secondSep + 1);

		int iterations;
		try {
			int parsed = Integer.parseInt(paramString);
			if (isLegacySha1) {
				if (parsed < LEGACY_MIN_STRENGTH || parsed > LEGACY_MAX_STRENGTH) {
					throw new IllegalArgumentException("PBKDF2-SHA1 strength out of bounds: " + parsed);
				}
				iterations = 1 << parsed;
			} else {
				if (parsed < MIN_ITERATIONS || parsed > MAX_ITERATIONS) {
					throw new IllegalArgumentException("PBKDF2-SHA256 iteration count out of bounds: " + parsed);
				}
				iterations = parsed;
			}
		} catch (NumberFormatException e) {
			throw new IllegalArgumentException("Invalid PBKDF2 iteration parameter", e);
		}

		Base64.Decoder base64Decoder = Base64.getDecoder();
		byte[] salt = base64Decoder.decode(saltString);
		byte[] hash = base64Decoder.decode(hashString);
		if (salt.length < 8 || hash.length < 16 || hash.length > 64) {
			throw new IllegalArgumentException("Invalid PBKDF2 salt or hash length");
		}
		return new PBKDF2Credential(stringifiedCredential, algorithm, salt, hash, iterations);
	}

	/**
	 * Parses an encoded PBKDF2 credential or returns a fail-closed Credential whose
	 * {@link #check(Object)} always returns {@code false}. Returning fail-closed instead
	 * of {@code null} prevents Jetty from falling back to plaintext {@link Password}.
	 */
	public static Credential fromEncodedOrReject(String stringifiedCredential) {
		try {
			return fromEncoded(stringifiedCredential);
		} catch (IllegalArgumentException e) {
			return REJECT_ALL;
		}
	}

	public static PBKDF2Credential fromPassword(String password) throws GeneralSecurityException {
		return fromPassword(password, DEFAULT_ITERATIONS);
	}

	public static PBKDF2Credential fromPassword(String password, int iterations) throws GeneralSecurityException {
		if (password == null) {
			throw new IllegalArgumentException("Password must not be null");
		}
		if (iterations < MIN_ITERATIONS || iterations > MAX_ITERATIONS) {
			throw new IllegalArgumentException("PBKDF2-SHA256 iteration count out of bounds: " + iterations);
		}
		SecureRandom random = new SecureRandom();
		byte[] salt = new byte[SALT_LENGTH];
		random.nextBytes(salt);

		char[] passwordChars = password.toCharArray();
		PBEKeySpec keySpec = new PBEKeySpec(passwordChars, salt, iterations, HASH_BITS);
		byte[] hash;
		try {
			SecretKeyFactory secretKeyFactory = SecretKeyFactory.getInstance(ALGORITHM);
			hash = secretKeyFactory.generateSecret(keySpec).getEncoded();
		} finally {
			keySpec.clearPassword();
			java.util.Arrays.fill(passwordChars, '\0');
		}

		Base64.Encoder base64Encoder = Base64.getEncoder();
		String stringifiedCredential = PREFIX + iterations + SEPARATOR + base64Encoder.encodeToString(salt)
				+ SEPARATOR + base64Encoder.encodeToString(hash);

		return new PBKDF2Credential(stringifiedCredential, ALGORITHM, salt, hash, iterations);
	}

	private boolean check(char[] passwordChars) {
		PBEKeySpec keySpec = new PBEKeySpec(passwordChars, salt, iterations, hash.length * 8);
		try {
			SecretKeyFactory secretKeyFactory = SecretKeyFactory.getInstance(algorithm);
			byte[] testHash = secretKeyFactory.generateSecret(keySpec).getEncoded();
			return MessageDigest.isEqual(hash, testHash);
		} catch (GeneralSecurityException gse) {
			throw new RuntimeException("Unable to check password", gse);
		} finally {
			keySpec.clearPassword();
		}
	}

	@Override
	public boolean check(Object credentials) {
		if (credentials == null) {
			return false;
		}
		if (credentials instanceof String) {
			char[] chars = ((String) credentials).toCharArray();
			try {
				return check(chars);
			} finally {
				java.util.Arrays.fill(chars, '\0');
			}
		}
		if (credentials instanceof Password) {
			char[] chars = ((Password) credentials).toString().toCharArray();
			try {
				return check(chars);
			} finally {
				java.util.Arrays.fill(chars, '\0');
			}
		}
		if (credentials instanceof char[]) {
			return check((char[]) credentials);
		}
		return false;
	}

	@Override
	public String toString() {
		return stringifiedCredential;
	}
}
