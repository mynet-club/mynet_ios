package main

import "github.com/mynet-club/mynet_agent/mobilebridge"

func canonicalGatewayURL(raw string) string { return mobilebridge.CanonicalGatewayURL(raw) }
