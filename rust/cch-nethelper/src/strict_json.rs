use std::fmt;

use serde::{
    Deserialize, Deserializer,
    de::{self, MapAccess, SeqAccess, Visitor},
};
use serde_json::{Map, Value};

use crate::{Error, Result, validate};

/// Validates the exact JSON to be passed to Xray, rejecting duplicate object members.
pub fn validate_json(bytes: &[u8]) -> Result<()> {
    let value: Unique = serde_json::from_slice(bytes)
        .map_err(|_| Error::Config("invalid or duplicate Xray JSON fields"))?;
    validate(&value.0)
}

struct Unique(Value);

impl<'de> Deserialize<'de> for Unique {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> std::result::Result<Self, D::Error> {
        deserializer.deserialize_any(UniqueVisitor)
    }
}

struct UniqueVisitor;

impl<'de> Visitor<'de> for UniqueVisitor {
    type Value = Unique;

    fn expecting(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str("JSON without duplicate object members")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut source: A) -> std::result::Result<Unique, A::Error> {
        let mut object = Map::new();
        while let Some((key, Unique(value))) = source.next_entry::<String, Unique>()? {
            if object.insert(key, value).is_some() {
                return Err(de::Error::custom("duplicate object member"));
            }
        }
        Ok(Unique(Value::Object(object)))
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut source: A) -> std::result::Result<Unique, A::Error> {
        let mut array = Vec::new();
        while let Some(Unique(value)) = source.next_element::<Unique>()? {
            array.push(value);
        }
        Ok(Unique(Value::Array(array)))
    }

    fn visit_bool<E: de::Error>(self, value: bool) -> std::result::Result<Unique, E> {
        Ok(Unique(Value::from(value)))
    }

    fn visit_i64<E: de::Error>(self, value: i64) -> std::result::Result<Unique, E> {
        Ok(Unique(Value::from(value)))
    }

    fn visit_u64<E: de::Error>(self, value: u64) -> std::result::Result<Unique, E> {
        Ok(Unique(Value::from(value)))
    }

    fn visit_f64<E: de::Error>(self, value: f64) -> std::result::Result<Unique, E> {
        Ok(Unique(Value::from(value)))
    }

    fn visit_str<E: de::Error>(self, value: &str) -> std::result::Result<Unique, E> {
        Ok(Unique(Value::from(value)))
    }

    fn visit_unit<E: de::Error>(self) -> std::result::Result<Unique, E> {
        Ok(Unique(Value::Null))
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::{RenderRequest, render};

    #[test]
    fn rejects_hidden_duplicate_outbounds_at_the_wire_boundary() {
        let request: RenderRequest = serde_json::from_value(json!({
            "listen_port":1080, "exit":{"address":"127.0.0.1","port":1081,"protocol":"socks5"}
        }))
        .unwrap();
        let config = render(request).unwrap().to_string();
        assert!(validate_json(config.as_bytes()).is_ok());
        let duplicate = format!(
            r#"{{"outbounds":[{{"protocol":"freedom"}}],{}"#,
            &config[1..]
        );
        assert!(validate_json(duplicate.as_bytes()).is_err());
    }
}
