//
//  MPCrypto.h
/*
 Copyright (c) 2026, Lawrence Livermore National Security, LLC.
 Produced at the Lawrence Livermore National Laboratory (cf, DISCLAIMER).
 Written by Charles Heizer <heizer1 at llnl.gov>.
 LLNL-CODE-636469 All rights reserved.
 
 This file is part of MacPatch, a program for installing and patching
 software.
 
 MacPatch is free software; you can redistribute it and/or modify it under
 the terms of the GNU General Public License (as published by the Free
 Software Foundation) version 2, dated June 1991.
 
 MacPatch is distributed in the hope that it will be useful, but WITHOUT ANY
 WARRANTY; without even the IMPLIED WARRANTY OF MERCHANTABILITY or FITNESS
 FOR A PARTICULAR PURPOSE. See the terms and conditions of the GNU General Public
 License for more details.
 
 You should have received a copy of the GNU General Public License along
 with MacPatch; if not, write to the Free Software Foundation, Inc.,
 59 Temple Place, Suite 330, Boston, MA 02111-1307 USA
 */

#import <Cocoa/Cocoa.h>

@interface MPCrypto : NSObject

/*! Get the Hash of a file
 * \param file The file to hash
 * \param type The hash type (MD5 or SHA1)
 * \returns Digest hash
 */
- (NSString *)getHashForFileForType:(NSString *)aFile type:(NSString *)aType;

/*! Get the Hash of a string
 * \param string The string to hash
 * \param type The hash type (MD5 or SHA1)
 * \returns Digest hash
 */
- (NSString *)getHashFromStringForType:(NSString *)inputStr type:(NSString *)aType;

/*! Get MD5 Hash of a file (Convienience Method)
 * \param file The file to hash
 * \returns Digest hash
 */
- (NSString *)md5HashForFile:(NSString *)aFilePath;

/*! Get SHA1 Hash of a file (Convienience Method)
 * \param file The file to hash
 * \returns Digest hash
 */
- (NSString *)sha1HashForFile:(NSString *)aFilePath;

- (int)generateRSAKeyPairOfSize:(unsigned)keySize error:(NSError **)error;
- (NSData *)exportPrivateKeyInFormat:(SecExternalFormat)format withPEM:(BOOL)withPEM error:(NSError **)error;
- (NSData *)exportPublicKeyInFormat:(SecExternalFormat)format withPEM:(BOOL)withPEM error:(NSError **)error;

- (SecKeyRef)getKeyRef:(NSData *)aKeyData;
- (SecKeyRef)getKeyRef:(NSData *)aKeyData format:(SecExternalFormat)aFormat;

/*! Strips the RSA Encoded Lines to return DER format key
 * \param key The key to strip the encoding from
 * \param isPublic Is a public key, default is private key
 * \returns A DER encoded key as NSString
 */
- (NSString *)stripAndEncodePEMKey:(NSString *)aKey isPublic:(BOOL)aPublic;

/*! Encrypt a string using a RSA key (Convienience Method)
 * \param stringToEncrypt The string to encrypt
 * \param key The RSA key to use to encrypt the string
 * \returns Encrypted string, Base64 encoded
 */
- (NSString *)encryptStringUsingKey:(NSString *)stringToEncrypt key:(SecKeyRef)aKey error:(NSError **)err;
/*! Encrypt a string using a RSA key
 * \param stringToEncrypt The string to encrypt
 * \param padding Choose SecPadding type
 * \param key The RSA key to use to encrypt the string
 * \returns Encrypted string, Base64 encoded
 */
- (NSString *)secKeyEncrypt:(SecKeyRef)aKey padding:(SecPadding)aSecPadding stringToEncrypt:(NSString *)AstringToEncrypt error:(NSError **)err;

/*! Decrypt a string using a RSA key (Convienience Method)
 * \param stringToDecrypt Base64 Encoded and encrypted string
 * \param key The RSA key to use to decrypt the string
 * \returns Decrypted string
 */
- (NSString *)decryptStringUsingKey:(NSString *)stringToDecrypt key:(SecKeyRef)aKey error:(NSError **)err;
/*! Decrypt a string using a RSA key
 * \param key The RSA key to use to decrypt the string
 * \param padding Choose SecPadding type
 * \param stringToDecrypt Base64 Encoded and encrypted string
 * \returns Decrypted string
 */
- (NSString *)secKeyDecrypt:(SecKeyRef)aKey padding:(SecPadding)aSecPadding stringToDecrypt:(NSString *)AstringToDecrypt error:(NSError **)err;

/*! Creates RSA/PEM Key Pair for client registration
 * \returns NSDictionary with keys
 */
- (NSDictionary *)rsaKeysForRegistration:(NSError **)error;

/*! Verify a server signature (RSA PKCS#1 v1.5, SHA-1, base64 encoded, what the API's signData produces)
 *  using a PEM public key (SubjectPublicKeyInfo or RSA PUBLIC KEY).
 *
 *  Unlike getKeyRef: this never asserts: a key or signature that is malformed returns NO, so
 *  data received from the network can not crash the agent.
 * \param aMessage The signed text
 * \param aSignatureB64 The base64 signature
 * \param aPublicKeyPEM The public key in PEM form
 * \returns YES only when the signature is valid for the message under that key
 */
- (BOOL)verifySignature:(NSString *)aSignatureB64 forMessage:(NSString *)aMessage publicKeyPEM:(NSString *)aPublicKeyPEM;

/*! Decide whether a server public key update (site key rotation) can be trusted.
 *
 *  The server answers a key request with its active public key and a signature made by the
 *  key the agent already holds, over "<new key hash>:<new public key PEM>". The update is
 *  accepted only when all of these hold:
 *   - the update has pubKey, pubKeyHash and signature
 *   - MD5(pubKey) equals pubKeyHash (the key was not altered in transit)
 *   - the signature verifies with the key the agent holds now (the chain of trust)
 *   - it is not the key the agent already holds
 * \param update The server answer (pubKey, pubKeyHash, signature)
 * \param currentPublicKeyPEM The server public key the agent holds now
 * \param reason Set to why the update was refused
 * \returns YES when the new key may replace the current one
 */
- (BOOL)siteKeyUpdateIsTrusted:(NSDictionary *)update currentPublicKey:(NSString *)currentPublicKeyPEM reason:(NSString **)reason;

/*! MD5 of a server public key, the same value as mp_site_keys.pubKeyHash (MD5 of the PEM text) */
- (NSString *)siteKeyHash:(NSString *)aPublicKeyPEM;

#pragma mark - Signed API responses (/api/v6)

/*! Result of checking a /api/v6 response */
typedef NS_ENUM(NSInteger, MPResponseCheck) {
    MPResponseCheckValid = 0,       ///< the signature verified
    MPResponseCheckInvalid,         ///< a signature is there and does not verify, or is missing or malformed
    MPResponseCheckNoKey            ///< the agent has no readable server public key, nothing could be checked
};

/*! A fresh random value for the X-MP-Nonce request header (32 characters of A-Za-z0-9) */
+ (NSString *)newRequestNonce;

/*! The string the server signs for a /api/v6 response. Every field is length prefixed, so one field
 *  can not run into the next. Must match shared/response_signing.py canonicalString on the server.
 * \param status HTTP status code of the response
 * \param method Request method (GET, POST)
 * \param path URL-decoded path of the request, not the full URL
 * \param query Raw query string without the question mark, "" when there is none
 * \param nonce The X-MP-Nonce value sent with the request
 * \param keyHash The X-MP-Key-Hash value of the response (the key that signed)
 * \param mode The X-MP-Verify-Mode value of the response (enforce or log)
 * \param body The response body exactly as received
 */
+ (NSData *)signedResponseString:(NSInteger)status method:(NSString *)method path:(NSString *)path query:(NSString *)query
                           nonce:(NSString *)nonce keyHash:(NSString *)keyHash mode:(NSString *)mode body:(NSData *)body;

/*! Verify the signature of a /api/v6 response (RSA PKCS#1 v1.5, SHA-256) against a PEM public key.
 *  Never asserts, a malformed key or signature returns NO.
 * \param signatureB64 X-MP-Signature, \param signedString from signedResponseString:..., \param publicKeyPEM the held key
 */
- (BOOL)verifyResponseSignature:(NSString *)signatureB64 signedString:(NSData *)signedString publicKeyPEM:(NSString *)publicKeyPEM;

/*! Check a complete /api/v6 response against the server public key the agent holds.
 * \param headers The response headers, looked up without regard to case
 * \param status, method, path, query, nonce, body  The request and response, see signedResponseString:
 * \param publicKeyPEM The server public key the agent holds, nil or empty gives MPResponseCheckNoKey
 * \param mode Set to the verify mode the response states ("enforce" or "log"), only meaningful when the result is MPResponseCheckValid
 * \param reason Set to why a response was refused
 */
- (MPResponseCheck)checkResponseHeaders:(NSDictionary *)headers status:(NSInteger)status method:(NSString *)method
                                   path:(NSString *)path query:(NSString *)query nonce:(NSString *)nonce
                                   body:(NSData *)body publicKeyPEM:(NSString *)publicKeyPEM
                                   mode:(NSString **)mode reason:(NSString **)reason;

@end
