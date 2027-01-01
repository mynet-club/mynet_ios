#ifndef MYNET_AGENT_H
#define MYNET_AGENT_H

#ifdef __cplusplus
extern "C" {
#endif

void MynetFreeString(char* ptr);
char* MynetAgentStart(char* homeDirC, char* defaultGatewayC, char* deviceNameC);
void MynetAgentSetBackground(int background);
void MynetAgentStop(void);
char* MynetAgentSetGateway(char* gatewayC);
char* MynetAgentLogin(char* emailC, char* passwordC, char* tenantC);
char* MynetAgentLogout(void);
char* MynetAgentListNodes(void);
char* MynetAgentClaimNode(char* nodeIDC);
char* MynetAgentClaimProbe(char* rawInputC);
char* MynetAgentClaimToken(char* rawInputC);
char* MynetAgentClaimTokenReuse(char* rawInputC);
char* MynetAgentClaimTokenForce(char* rawInputC);
char* MynetAgentSyncBundle(int forceC);
void MynetAgentNetworkRebound(long long generation);
void MynetAgentUpdateVpnStatsV2(long long generation, int runningC, char* localIPC, int peersOnlineC, int peersTotalC, long long rxBytesC, long long txBytesC);
char* MynetAgentGetState(void);
int MynetDnsShouldProxy(char* qname);
int MynetDnsQueryDomestic(unsigned char* req, int reqLen, unsigned char* respBuf, int respCap);
char* MynetDnsInit(char* homeDirC);
char* MynetDnsReload(void);
char* MynetDnsRefreshBaseline(void);

#ifdef __cplusplus
}
#endif

#endif /* MYNET_AGENT_H */
