package main

import (
	"crypto/x509/pkix"
	"encoding/asn1"
)

func marshalName(name pkix.Name) ([]byte, error) { return asn1.Marshal(name.ToRDNSequence()) }
