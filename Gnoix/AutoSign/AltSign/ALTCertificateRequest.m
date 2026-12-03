//
//  ALTCertificateRequest.m
//  AltSign
//
//  Created by Riley Testut on 5/21/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

#import "ALTCertificateRequest.h"
#import <openssl/rsa.h>
#import <openssl/evp.h>
#import <openssl/x509.h>
#import <openssl/pem.h>
#import <openssl/bn.h>

@implementation ALTCertificateRequest

- (nullable instancetype)init
{
    self = [super init];
    if (self)
    {
        EVP_PKEY *pkey = EVP_PKEY_new();
        BIGNUM *e = BN_new();
        BN_set_word(e, RSA_F4);
        RSA *rsa = RSA_new();
        if (RSA_generate_key_ex(rsa, 2048, e, NULL) != 1)
        {
            if (e) BN_free(e);
            if (rsa) RSA_free(rsa);
            if (pkey) EVP_PKEY_free(pkey);
            return nil;
        }
        BN_free(e);
        EVP_PKEY_assign_RSA(pkey, rsa);
        
        // Create Certificate Signing Request (CSR)
        X509_REQ *req = X509_REQ_new();
        X509_REQ_set_version(req, 0); // version 1
        X509_REQ_set_pubkey(req, pkey);
        
        X509_NAME *name = X509_NAME_new();
        X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, (const unsigned char *)"Apple Development: Gnoix", -1, -1, 0);
        X509_NAME_add_entry_by_txt(name, "C", MBSTRING_ASC, (const unsigned char *)"US", -1, -1, 0);
        X509_REQ_set_subject_name(req, name);
        X509_NAME_free(name);
        
        if (X509_REQ_sign(req, pkey, EVP_sha256()) <= 0)
        {
            X509_REQ_free(req);
            EVP_PKEY_free(pkey);
            return nil;
        }
        
        // Export CSR as PEM Data
        BIO *csrBio = BIO_new(BIO_s_mem());
        PEM_write_bio_X509_REQ(csrBio, req);
        char *csrBuffer = NULL;
        long csrLen = BIO_get_mem_data(csrBio, &csrBuffer);
        _data = [NSData dataWithBytes:csrBuffer length:csrLen];
        BIO_free(csrBio);
        X509_REQ_free(req);
        
        // Export Private Key as PEM Data
        BIO *keyBio = BIO_new(BIO_s_mem());
        PEM_write_bio_PrivateKey(keyBio, pkey, NULL, NULL, 0, NULL, NULL);
        char *keyBuffer = NULL;
        long keyLen = BIO_get_mem_data(keyBio, &keyBuffer);
        _privateKey = [NSData dataWithBytes:keyBuffer length:keyLen];
        BIO_free(keyBio);
        EVP_PKEY_free(pkey);
    }
    return self;
}

@end
