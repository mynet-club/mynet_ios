package main

import (
	"github.com/mynet-club/mynet_agent/mobilebridge"
	"github.com/mynet-club/mynet_agent/mynet"
)

var globalSmartDNS = mobilebridge.NewMatcher("")

func queryDomesticDNS(req []byte) ([]byte, error) {
	return mynet.QueryMobileDirect(req)
}

func resetDirectDNS() { mynet.ResetMobileDNS() }
