public with sharing class CurrencyUpdater implements Schedulable {
    private static final String RATES_ENDPOINT = 'callout:CurrencyAPI/latest';
    private static final String ORG_API_ENDPOINT =
        'callout:SalesforceOrgAPI/services/data/v68.0';
    private static final Integer CALLOUT_TIMEOUT_MS = 120000;

    @future(callout=true)
    public static void updateRates() {
        try {
            refreshRates();
        } catch (Exception e) {
            logError('Rate refresh failed: ' + e.getMessage() + ' ' + e.getStackTraceString());
        }
    }

    public void execute(SchedulableContext context) {
        updateRates();
    }

    private static void refreshRates() {
        HttpResponse ratesResponse = sendRequest(RATES_ENDPOINT, 'GET', null);
        if (!isSuccessful(ratesResponse)) {
            logHttpError('Currency API', ratesResponse);
            return;
        }

        Map<String, Object> payload;
        try {
            payload = (Map<String, Object>) JSON.deserializeUntyped(ratesResponse.getBody());
        } catch (Exception e) {
            logError('Currency API returned invalid JSON: ' + e.getMessage());
            return;
        }
        if (payload == null) {
            logError('Currency API returned an empty JSON response.');
            return;
        }

        Object successValue = payload.get('success');
        if (successValue != null && String.valueOf(successValue).equalsIgnoreCase('false')) {
            logError('Currency API reported an error: ' + truncate(JSON.serialize(payload.get('error'))));
            return;
        }

        String apiBase = payload.containsKey('base')
            ? String.valueOf(payload.get('base')).trim().toUpperCase()
            : null;
        if (String.isBlank(apiBase)) {
            logError('Currency API response is missing its base currency.');
            return;
        }

        Map<String, Object> apiRates;
        try {
            Map<String, Object> responseRates = (Map<String, Object>) payload.get('rates');
            apiRates = new Map<String, Object>();
            if (responseRates != null) {
                for (String code : responseRates.keySet()) {
                    apiRates.put(code.toUpperCase(), responseRates.get(code));
                }
            }
        } catch (Exception e) {
            logError('Currency API response has an invalid rates object.');
            return;
        }
        if (apiRates.isEmpty()) {
            logError('Currency API response has no rates.');
            return;
        }

        List<Object> activeCurrencies = fetchActiveCurrencies();
        if (activeCurrencies == null || activeCurrencies.isEmpty()) {
            return;
        }

        String corporateIsoCode;
        Decimal corporateApiRate;
        for (Object rawRecord : activeCurrencies) {
            Map<String, Object> record = (Map<String, Object>) rawRecord;
            if (record.get('IsCorporate') == true) {
                corporateIsoCode = String.valueOf(record.get('IsoCode')).toUpperCase();
                corporateApiRate = parseRate(apiRates, corporateIsoCode, apiBase);
                break;
            }
        }
        if (String.isBlank(corporateIsoCode) || corporateApiRate == null) {
            logError('Currency API response is missing a valid rate for the org corporate currency.');
            return;
        }

        List<Object> updates = new List<Object>();
        for (Object rawRecord : activeCurrencies) {
            Map<String, Object> record = (Map<String, Object>) rawRecord;
            String isoCode = String.valueOf(record.get('IsoCode')).toUpperCase();
            String recordId = String.valueOf(record.get('Id'));
            Decimal apiRate = parseRate(apiRates, isoCode, apiBase);
            if (apiRate == null) {
                logError('Currency API response is missing a valid rate for active currency '
                    + isoCode + '; no rates were updated.');
                return;
            }
            if (String.isBlank(recordId)) {
                logError('Salesforce returned an active currency without an Id; no rates were updated.');
                return;
            }

            Decimal conversionRate = apiRate / corporateApiRate;
            Decimal currentRate = Decimal.valueOf(String.valueOf(record.get('ConversionRate')));
            if (currentRate != conversionRate) {
                updates.add(new Map<String, Object>{
                    'attributes' => new Map<String, Object>{ 'type' => 'CurrencyType' },
                    'Id' => recordId,
                    'ConversionRate' => conversionRate
                });
            }
        }

        if (updates.isEmpty()) {
            System.debug(LoggingLevel.INFO, 'CurrencyUpdater: all active currency rates are current.');
            return;
        }

        applyCurrencyUpdates(updates);
    }

    private static List<Object> fetchActiveCurrencies() {
        String soql = 'SELECT Id, IsoCode, ConversionRate, IsActive, IsCorporate '
            + 'FROM CurrencyType WHERE IsActive = true LIMIT 200';
        String endpoint = ORG_API_ENDPOINT + '/query/?q='
            + EncodingUtil.urlEncode(soql, 'UTF-8');
        HttpResponse response = sendRequest(endpoint, 'GET', null);
        if (!isSuccessful(response)) {
            logHttpError('Salesforce CurrencyType query', response);
            return null;
        }

        try {
            Map<String, Object> result = (Map<String, Object>) JSON.deserializeUntyped(response.getBody());
            if (result.get('done') != true) {
                logError('Salesforce returned an incomplete CurrencyType query result.');
                return null;
            }
            return (List<Object>) result.get('records');
        } catch (Exception e) {
            logError('Salesforce returned an invalid CurrencyType query response: ' + e.getMessage());
            return null;
        }
    }

    private static void applyCurrencyUpdates(List<Object> updates) {
        HttpResponse response = sendRequest(
            ORG_API_ENDPOINT + '/composite/sobjects/CurrencyType',
            'PATCH',
            JSON.serialize(new Map<String, Object>{
                'allOrNone' => true,
                'records' => updates
            })
        );
        if (!isSuccessful(response)) {
            logHttpError('Salesforce CurrencyType update', response);
            return;
        }

        try {
            List<Object> results = (List<Object>) JSON.deserializeUntyped(response.getBody());
            for (Object rawResult : results) {
                Map<String, Object> result = (Map<String, Object>) rawResult;
                if (result.get('success') != true) {
                    logError('Salesforce rejected a CurrencyType update: '
                        + truncate(JSON.serialize(result.get('errors'))));
                    return;
                }
            }
        } catch (Exception e) {
            logError('Salesforce returned an invalid CurrencyType update response: ' + e.getMessage());
            return;
        }

        System.debug(LoggingLevel.INFO, 'CurrencyUpdater: updated rates for '
            + updates.size() + ' active currencies.');
    }

    private static HttpResponse sendRequest(String endpoint, String method, String body) {
        HttpRequest request = new HttpRequest();
        request.setEndpoint(endpoint);
        request.setMethod(method);
        request.setHeader('Accept', 'application/json');
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        if (String.isNotBlank(body)) {
            request.setHeader('Content-Type', 'application/json');
            request.setBody(body);
        }
        return new Http().send(request);
    }

    private static Boolean isSuccessful(HttpResponse response) {
        return response != null
            && response.getStatusCode() >= 200
            && response.getStatusCode() < 300
            && String.isNotBlank(response.getBody());
    }

    private static Decimal parseRate(
        Map<String, Object> rates,
        String isoCode,
        String apiBase
    ) {
        if (isoCode == apiBase) {
            return 1;
        }

        Object value = rates.get(isoCode);
        if (value == null) {
            return null;
        }

        try {
            Decimal rate = Decimal.valueOf(String.valueOf(value));
            return rate > 0 ? rate : null;
        } catch (Exception e) {
            return null;
        }
    }

    private static void logHttpError(String service, HttpResponse response) {
        if (response == null) {
            logError(service + ' returned no response.');
            return;
        }
        logError(service + ' returned HTTP ' + response.getStatusCode() + ': '
            + truncate(response.getBody()));
    }

    private static String truncate(String value) {
        if (String.isBlank(value)) {
            return '';
        }
        return value.length() > 500 ? value.substring(0, 500) : value;
    }

    private static void logError(String message) {
        System.debug(LoggingLevel.ERROR, 'CurrencyUpdater: ' + message);
    }
}
