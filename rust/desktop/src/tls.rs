//! KDE Connect peers use self-issued identities. TLS verifies possession of
//! the key; the session layer pins its fingerprint after explicit pairing.
use crate::profile::{Identity, Result};
use rustls::{
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    crypto::{self, WebPkiSupportedAlgorithms},
    pki_types::{
        CertificateDer, PrivatePkcs8KeyDer, ServerName, SubjectPublicKeyInfoDer, UnixTime,
    },
    server::danger::{ClientCertVerified, ClientCertVerifier},
    CertificateError, ClientConfig, DigitallySignedStruct, DistinguishedName, Error, ServerConfig,
    SignatureScheme,
};
use std::sync::Arc;

#[derive(Debug)]
struct PeerKey(WebPkiSupportedAlgorithms);
// Existing paired Macs may present X.509 v1 identities. Verify the TLS
// transcript against the certificate's public key, independently of PKI version.
fn peer_spki<'a>(
    cert: &'a CertificateDer<'_>,
) -> std::result::Result<SubjectPublicKeyInfoDer<'a>, Error> {
    nearo_core::phone::subject_public_key_info(cert.as_ref())
        .map(SubjectPublicKeyInfoDer::from)
        .ok_or_else(|| CertificateError::BadEncoding.into())
}

macro_rules! verify_signatures {
    () => {
        fn verify_tls12_signature(
            &self,
            message: &[u8],
            cert: &CertificateDer<'_>,
            sig: &DigitallySignedStruct,
        ) -> std::result::Result<HandshakeSignatureValid, Error> {
            let spki = peer_spki(cert)?;
            let key = webpki::RawPublicKeyEntity::try_from(&spki)
                .map_err(|_| CertificateError::BadEncoding)?;
            let (_, algorithms) = self
                .0
                .mapping
                .iter()
                .find(|(scheme, _)| *scheme == sig.scheme)
                .ok_or(rustls::PeerMisbehaved::SignedHandshakeWithUnadvertisedSigScheme)?;
            for algorithm in *algorithms {
                if key
                    .verify_signature(*algorithm, message, sig.signature())
                    .is_ok()
                {
                    return Ok(HandshakeSignatureValid::assertion());
                }
            }
            Err(CertificateError::BadSignature.into())
        }
        fn verify_tls13_signature(
            &self,
            message: &[u8],
            cert: &CertificateDer<'_>,
            sig: &DigitallySignedStruct,
        ) -> std::result::Result<HandshakeSignatureValid, Error> {
            crypto::verify_tls13_signature_with_raw_key(message, &peer_spki(cert)?, sig, &self.0)
        }
        fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
            self.0.supported_schemes()
        }
    };
}
impl ServerCertVerifier for PeerKey {
    fn verify_server_cert(
        &self,
        _: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> std::result::Result<ServerCertVerified, Error> {
        Ok(ServerCertVerified::assertion())
    }
    verify_signatures!();
}
impl ClientCertVerifier for PeerKey {
    fn root_hint_subjects(&self) -> &[DistinguishedName] {
        &[]
    }
    fn verify_client_cert(
        &self,
        _: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: UnixTime,
    ) -> std::result::Result<ClientCertVerified, Error> {
        Ok(ClientCertVerified::assertion())
    }
    verify_signatures!();
}
pub struct Config {
    pub accept: tokio_rustls::TlsAcceptor,
    pub connect: tokio_rustls::TlsConnector,
}
impl Config {
    pub fn new(id: &Identity) -> Result<Self> {
        let key = PrivatePkcs8KeyDer::from(id.key.clone()).into();
        let signer = crypto::ring::sign::any_supported_type(&key)?;
        let public = signer.public_key().ok_or("Missing public key")?;
        if nearo_core::phone::subject_public_key_info(&id.cert) != Some(public.as_ref()) {
            return Err("Stored phone identity and key do not match".into());
        }
        Self::with_signer(id.cert.clone(), signer)
    }

    pub fn with_signer(cert: Vec<u8>, signer: Arc<dyn rustls::sign::SigningKey>) -> Result<Self> {
        let provider = Arc::new(crypto::ring::default_provider());
        let peer = Arc::new(PeerKey(provider.signature_verification_algorithms));
        let certified = rustls::sign::CertifiedKey::new(vec![CertificateDer::from(cert)], signer);
        let resolver = Arc::new(rustls::sign::SingleCertAndKey::from(certified));
        let server = ServerConfig::builder_with_provider(provider.clone())
            .with_safe_default_protocol_versions()?
            .with_client_cert_verifier(peer.clone())
            .with_cert_resolver(resolver.clone());
        let mut client = ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()?
            .dangerous()
            .with_custom_certificate_verifier(peer)
            .with_client_cert_resolver(resolver);
        client.resumption = rustls::client::Resumption::disabled();
        Ok(Self {
            accept: Arc::new(server).into(),
            connect: Arc::new(client).into(),
        })
    }
}
