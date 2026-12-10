//! This device's certificate and private key, and how it presents itself.

use anyhow::Context;
use localsend::crypto::cert::fingerprint_from_cert_der;
use localsend::http::dto_v2::RegisterDtoV2;
use localsend::http::server::TlsConfig;
use localsend::http::state::ClientInfo;
use localsend::model::discovery::{DeviceType, PROTOCOL_VERSION_V2, ProtocolType};
use localsend::multicast::MulticastDevice;

/// Other devices remember this device by the fingerprint of its certificate,
/// so the app has to keep the certificate.
#[derive(Clone)]
pub struct Certificate {
    pub cert_pem: String,
    pub key_pem: String,
    pub fingerprint: String,
}

impl Certificate {
    pub fn new(cert_pem: String, key_pem: String) -> anyhow::Result<Self> {
        let block = pem::parse(&cert_pem).context("Invalid certificate")?;
        pem::parse(&key_pem).context("Invalid private key")?;
        Ok(Self {
            fingerprint: fingerprint_from_cert_der(block.contents()),
            cert_pem,
            key_pem,
        })
    }
}

/// Generates the identity of a new device, in the format in which LocalSend
/// stores it.
pub fn generate() -> anyhow::Result<serde_json::Value> {
    let cert = localsend::crypto::cert::generate_self_signed()?;
    Ok(serde_json::json!({
        "privateKey": cert.private_key_pem,
        "publicKey": cert.public_key_pem,
        "certificate": cert.certificate_pem,
        "certificateHash": cert.fingerprint,
    }))
}

/// How this device presents itself to others.
pub struct Identity {
    pub certificate: Certificate,
    pub alias: String,
    pub device_model: Option<String>,
    pub device_type: DeviceType,
    pub port: u16,
    pub protocol: ProtocolType,
}

impl Identity {
    pub fn tls_config(&self) -> TlsConfig {
        TlsConfig {
            cert: self.certificate.cert_pem.clone(),
            private_key: self.certificate.key_pem.clone(),
        }
    }

    pub fn client_info(&self) -> ClientInfo {
        ClientInfo {
            alias: self.alias.clone(),
            version: PROTOCOL_VERSION_V2.to_string(),
            device_model: self.device_model.clone(),
            device_type: Some(self.device_type.clone()),
            token: self.certificate.fingerprint.clone(),
        }
    }

    pub fn register_dto(&self) -> RegisterDtoV2 {
        RegisterDtoV2 {
            alias: self.alias.clone(),
            version: PROTOCOL_VERSION_V2.to_string(),
            device_model: self.device_model.clone(),
            device_type: Some(self.device_type.clone()),
            fingerprint: self.certificate.fingerprint.clone(),
            port: self.port,
            protocol: self.protocol,
            download: false,
        }
    }

    pub fn multicast_device(&self) -> MulticastDevice {
        MulticastDevice {
            alias: self.alias.clone(),
            version: PROTOCOL_VERSION_V2.to_string(),
            device_model: self.device_model.clone(),
            device_type: Some(self.device_type.clone()),
            fingerprint: self.certificate.fingerprint.clone(),
            port: self.port,
            protocol: self.protocol,
            download: false,
        }
    }
}
