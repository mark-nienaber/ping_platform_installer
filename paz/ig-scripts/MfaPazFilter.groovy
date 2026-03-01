import org.forgerock.http.protocol.Request
import org.forgerock.http.protocol.Response
import org.forgerock.http.protocol.Status
import org.forgerock.http.header.LocationHeader
import groovy.json.JsonBuilder
import groovy.json.JsonSlurper

// Configuration (injected as top-level bindings from route args)
def mfaPrefix = binding.hasVariable('mfaPath') ? mfaPath : "/secure/mfa"
def igBaseUrlVal = binding.hasVariable('igBaseUrl') ? igBaseUrl : "https://platform.example.com:9443"
def defaultTreeVal = binding.hasVariable('defaultTree') ? defaultTree : "AEMOSTEPUP"
def returnPathVal = binding.hasVariable('returnPath') ? returnPath : "/secure/mfa"
def amContextVal = binding.hasVariable('amContext') ? amContext : "am"

// Only apply PAZ check for /secure/mfa paths; pass through everything else
if (!request.uri.path.startsWith(mfaPrefix)) {
    return next.handle(context, request)
}

// Loop prevention: if stepup=done is in the query, don't redirect again
def stepupDone = request.uri.query?.contains("stepup=done")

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

// Call PingAuthorize PDP API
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
        def pStatusCode = (pdpJson.status?.code ?: "UNKNOWN").toString()

        if (authorized) {
            // Add decision headers and forward to backend
            request.headers.add("X-PAZ-Decision", decision)
            request.headers.add("X-PAZ-Authorised", "true")
            request.headers.add("X-PAZ-Decision-Id", decisionId)
            request.headers.add("X-PAZ-Status-Code", pStatusCode)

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
        }

        // --- Not authorized ---

        // Look for auth-challenge statement
        def authChallenge = pdpJson.statements?.find { stmt ->
            stmt.code == "auth-challenge" || stmt.name == "auth-challenge"
        }

        if (authChallenge && !stepupDone) {
            // Extract tree name from acrValues
            def acrValues = null
            if (authChallenge.payload) {
                if (authChallenge.payload instanceof Map) {
                    acrValues = authChallenge.payload.acrValues ?: authChallenge.payload.acr_values
                } else {
                    try {
                        def payloadMap = new JsonSlurper().parseText(authChallenge.payload.toString())
                        acrValues = payloadMap.acrValues ?: payloadMap.acr_values
                    } catch (Exception e) {
                        acrValues = authChallenge.payload.toString()
                    }
                }
            }
            if (acrValues instanceof List) acrValues = acrValues[0]
            def treeName = (acrValues ?: defaultTreeVal).toString()

            // Build redirect URL through IG (same origin) with stepup=done marker
            def returnUrl = "${igBaseUrlVal}${returnPathVal}?stepup=done"
            def returnEnc = java.net.URLEncoder.encode(returnUrl, "UTF-8")
            def treeEnc = java.net.URLEncoder.encode(treeName, "UTF-8")
            def stepUpUrl = "${igBaseUrlVal}/${amContextVal}/XUI/" +
                "?realm=%2Falpha" +
                "&goto=${returnEnc}" +
                "&authIndexType=service" +
                "&authIndexValue=${treeEnc}"

            logger.info("PAZ auth-challenge: redirecting to journey '${treeName}'")

            // 303 forces GET even if original was POST
            def resp = new Response(Status.SEE_OTHER)
            resp.headers.put(new LocationHeader(stepUpUrl))
            resp.headers.put("Cache-Control", "no-store")
            return newResultPromise(resp)
        }

        // No auth-challenge or step-up already done — return 403
        if (stepupDone) {
            logger.warn("Step-up completed but PAZ still denying access")
        }
        def details = [
            decision  : decision,
            authorized: false,
            decisionId: decisionId,
            statusCode: pStatusCode
        ]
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
    },
    { error ->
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
