public with sharing class CurrencyUpdater implements Schedulable {
    private static final String NAMED_CREDENTIAL_ENDPOINT = 'callout:CurrencyAPI/latest';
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
        HttpRequest request = new HttpRequest();
        request.setEndpoint(NAMED_CREDENTIAL_ENDPOINT);
        request.setMethod('GET');
        request.setHeader('Accept', 'application/json');
        request.setTimeout(CALLOUT_TIMEOUT_MS);

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (CalloutException e) {
            logError('Currency API callout failed: ' + e.getMessage());
            return;
        }

        if (response.getStatusCode() < 200 || response.getStatusCode() >= 300) {
            logError('Currency API returned HTTP ' + response.getStatusCode() + ': '
                + truncate(response.getBody()));
            return;
        }
        if (String.isBlank(response.getBody())) {
            logError('Currency API returned an empty response.');
            return;
        }

        Map<String, Object> payload;
        try {
            payload = (Map<String, Object>) JSON.deserializeUntyped(response.getBody());
        } catch (Exception e) {
            logError('Currency API returned invalid JSON: ' + e.getMessage());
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
            apiRates = (Map<String, Object>) payload.get('rates');
        } catch (Exception e) {
            logError('Currency API response has an invalid rates object.');
            return;
        }
        if (apiRates == null || apiRates.isEmpty()) {
            logError('Currency API response has no rates.');
            return;
        }

        Organization orgSettings = [
            SELECT DefaultCurrencyIsoCode
            FROM Organization
            LIMIT 1
        ];
        String orgBase = orgSettings.DefaultCurrencyIsoCode.toUpperCase();
        Decimal orgBaseRate = parseRate(apiRates, orgBase, apiBase);
        if (orgBaseRate == null) {
            logError('Currency API response does not include a valid rate for the org base currency '
                + orgBase + '.');
            return;
        }

        List<CurrencyType> activeCurrencies = [
            SELECT IsoCode, ConversionRate
            FROM CurrencyType
            WHERE IsActive = true
        ];
        List<CurrencyType> updates = new List<CurrencyType>();

        for (CurrencyType currency : activeCurrencies) {
            String isoCode = currency.IsoCode.toUpperCase();
            Decimal apiRate = parseRate(apiRates, isoCode, apiBase);
            if (apiRate == null) {
                logError('Currency API response is missing a valid rate for active currency '
                    + isoCode + '; no rates were updated.');
                return;
            }

            // CurrencyType rates are relative to the org currency, not necessarily the API base.
            Decimal conversionRate = apiRate / orgBaseRate;
            if (currency.ConversionRate != conversionRate) {
                currency.ConversionRate = conversionRate;
                updates.add(currency);
            }
        }

        if (updates.isEmpty()) {
            System.debug(LoggingLevel.INFO, 'CurrencyUpdater: all active currency rates are current.');
            return;
        }

        update updates;
        System.debug(LoggingLevel.INFO, 'CurrencyUpdater: updated rates for '
            + updates.size() + ' active currencies.');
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

        Decimal rate;
        try {
            rate = Decimal.valueOf(String.valueOf(value));
        } catch (Exception e) {
            return null;
        }
        return rate > 0 ? rate : null;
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
