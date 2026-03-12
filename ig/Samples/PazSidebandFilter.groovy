import org.forgerock.http.protocol.Request
import org.forgerock.http.protocol.Response
import org.forgerock.http.protocol.Status
import groovy.json.JsonBuilder
import groovy.json.JsonSlurper

// Build the PDP API request payload
def pdpPayload = new JsonBuilder([
    action          : "inbound-GET",
    service         : "Default",
    identityProvider: "",
    domain          : "",
    attributes      : [
        "HttpRequest.RequestURI" : request.uri.toString(),
        "HttpRequest.IPAddress"  : "127.0.0.1"
    ]
]).toString()

// Call PingAuthorize PDP API (governance-engine)
def pdpRequest = new Request()
pdpRequest.method = "POST"
def pazBaseUrlVal = binding.hasVariable('pazBaseUrl') ? pazBaseUrl : "https://paz.example.com:7443"
pdpRequest.uri = "${pazBaseUrlVal}/governance-engine"
pdpRequest.headers.add("Content-Type", "application/json")
pdpRequest.entity.string = pdpPayload

return http.send(pdpRequest)
    .thenAsync({ pdpResponse ->
        def responseBody = pdpResponse.entity.string
        def pdpJson = new JsonSlurper().parseText(responseBody)

        def authorized = pdpJson.authorised ?: false
        def decision = (pdpJson.decision ?: "UNKNOWN").toString()
        def decisionId = (pdpJson.id ?: "unknown").toString()
        def statusCode = (pdpJson.status?.code ?: "UNKNOWN").toString()

        if (!authorized) {
            // Build a 403 response with the PDP decision details
            def details = [
                decision  : decision,
                authorized: false,
                decisionId: decisionId,
                statusCode: statusCode
            ]

            // Include any policy statements/advice
            if (pdpJson.statements) {
                details.statements = pdpJson.statements.collect { stmt ->
                    def s = [:]
                    if (stmt.name) s.name = stmt.name
                    if (stmt.code) s.code = stmt.code
                    if (stmt.payload) s.payload = stmt.payload
                    if (stmt.message) s.message = stmt.message
                    if (stmt.obligation) s.obligation = stmt.obligation
                    return s
                }
            }

            def denyResponse = new Response(Status.FORBIDDEN)
            denyResponse.headers.add("Content-Type", "application/json")
            denyResponse.entity.string = new JsonBuilder(details).toPrettyString()
            return newResultPromise(denyResponse)
        }

        // Authorized — add decision headers and forward to backend
        request.headers.add("X-PAZ-Decision", decision)
        request.headers.add("X-PAZ-Authorised", "true")
        request.headers.add("X-PAZ-Decision-Id", decisionId)
        request.headers.add("X-PAZ-Status-Code", statusCode)

        if (pdpJson.statements) {
            pdpJson.statements.eachWithIndex { stmt, idx ->
                request.headers.add("X-PAZ-Statement-${idx}-Name", (stmt.name ?: "").toString())
                request.headers.add("X-PAZ-Statement-${idx}-Code", (stmt.code ?: "").toString())
                if (stmt.payload) {
                    request.headers.add("X-PAZ-Statement-${idx}-Payload", stmt.payload.toString())
                }
            }
        }

        return next.handle(context, request)
    },
    { error ->
        // If PDP call fails, deny by default with error details
        logger.error("PAZ PDP API call failed: " + error.message)
        def errorResponse = new Response(Status.FORBIDDEN)
        errorResponse.headers.add("Content-Type", "application/json")
        errorResponse.entity.string = new JsonBuilder([
            decision  : "ERROR",
            authorized: false,
            error     : "PDP call failed: " + error.message
        ]).toPrettyString()
        return newResultPromise(errorResponse)
    })
