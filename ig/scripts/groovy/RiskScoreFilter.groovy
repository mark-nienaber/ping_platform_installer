import org.forgerock.http.protocol.Request

def riskRequest = new Request()
riskRequest.method = 'GET'
riskRequest.uri = 'https://mocki.io/v1/8ad92bef-b144-48f8-a2b9-ce48d138e5a5'

return http.send(riskRequest).thenAsync({ riskResponse ->
    def riskJson = riskResponse.entity.json
    def riskScore = riskJson.riskScore
    request.headers.add('X-Risk-Score', riskScore.toString())
    return next.handle(context, request)
})
