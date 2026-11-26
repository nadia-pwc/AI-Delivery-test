@IsTest
private class CurrencyUpdaterTest {
    private class CurrencyRatesMock implements HttpCalloutMock {
        private Integer statusCode;
        private String responseBody;

        CurrencyRatesMock(Integer statusCode, String responseBody) {
            this.statusCode = statusCode;
            this.responseBody = responseBody;
        }

        public HttpResponse respond(HttpRequest request) {
            System.assertEquals('GET', request.getMethod());
            System.assertEquals('callout:CurrencyAPI/latest', request.getEndpoint());

            HttpResponse response = new HttpResponse();
            response.setStatusCode(statusCode);
            response.setHeader('Content-Type', 'application/json');
            response.setBody(responseBody);
            return response;
        }
    }

    private static void runRefresh(Integer statusCode, String responseBody) {
        Test.setMock(
            HttpCalloutMock.class,
            new CurrencyRatesMock(statusCode, responseBody)
        );
        Test.startTest();
        CurrencyUpdater.updateRates();
        Test.stopTest();
    }

    private static Map<String, Decimal> getActiveRates() {
        Map<String, Decimal> rates = new Map<String, Decimal>();
        for (CurrencyType currency : [
            SELECT IsoCode, ConversionRate
            FROM CurrencyType
            WHERE IsActive = true
        ]) {
            rates.put(currency.IsoCode, currency.ConversionRate);
        }
        return rates;
    }

    private static void assertRatesUnchanged(Map<String, Decimal> originalRates) {
        for (CurrencyType currency : [
            SELECT IsoCode, ConversionRate
            FROM CurrencyType
            WHERE IsActive = true
        ]) {
            System.assertEquals(
                originalRates.get(currency.IsoCode),
                currency.ConversionRate,
                'Unexpected rate change for ' + currency.IsoCode
            );
        }
    }

    @IsTest
    static void updatesActiveCurrenciesUsingOrgBaseRate() {
        Organization orgSettings = [
            SELECT DefaultCurrencyIsoCode
            FROM Organization
            LIMIT 1
        ];
        String orgBase = orgSettings.DefaultCurrencyIsoCode.toUpperCase();
        String apiBase = orgBase == 'EUR' ? 'USD' : 'EUR';

        Map<String, Object> rates = new Map<String, Object>{
            apiBase => 1,
            orgBase => 2
        };
        for (CurrencyType currency : [
            SELECT IsoCode
            FROM CurrencyType
            WHERE IsActive = true
        ]) {
            String isoCode = currency.IsoCode.toUpperCase();
            if (isoCode != apiBase && isoCode != orgBase) {
                rates.put(isoCode, 4);
            }
        }

        String responseBody = JSON.serialize(new Map<String, Object>{
            'base' => apiBase,
            'rates' => rates
        });
        runRefresh(200, responseBody);

        for (CurrencyType currency : [
            SELECT IsoCode, ConversionRate
            FROM CurrencyType
            WHERE IsActive = true
        ]) {
            String isoCode = currency.IsoCode.toUpperCase();
            Decimal expectedRate = isoCode == apiBase ? 0.5 : (isoCode == orgBase ? 1 : 2);
            System.assertEquals(expectedRate, currency.ConversionRate, 'Unexpected rate for ' + isoCode);
        }
    }

    @IsTest
    static void leavesRatesUnchangedWhenApiRatesAreCurrent() {
        Organization orgSettings = [
            SELECT DefaultCurrencyIsoCode
            FROM Organization
            LIMIT 1
        ];
        String orgBase = orgSettings.DefaultCurrencyIsoCode.toUpperCase();
        Map<String, Object> rates = new Map<String, Object>();

        for (CurrencyType currency : [
            SELECT IsoCode, ConversionRate
            FROM CurrencyType
            WHERE IsActive = true
        ]) {
            if (currency.IsoCode.toUpperCase() != orgBase) {
                rates.put(currency.IsoCode, currency.ConversionRate);
            }
        }

        Map<String, Decimal> originalRates = getActiveRates();
        String responseBody = JSON.serialize(new Map<String, Object>{
            'base' => orgBase,
            'rates' => rates
        });
        runRefresh(200, responseBody);
        assertRatesUnchanged(originalRates);
    }

    @IsTest
    static void leavesRatesUnchangedWhenApiReturnsHttpError() {
        Map<String, Decimal> originalRates = getActiveRates();
        runRefresh(401, '{"error":"Unauthorized"}');
        assertRatesUnchanged(originalRates);
    }

    @IsTest
    static void leavesRatesUnchangedWhenApiReportsFailure() {
        Map<String, Decimal> originalRates = getActiveRates();
        runRefresh(200, '{"success":false,"error":{"code":101}}');
        assertRatesUnchanged(originalRates);
    }

    @IsTest
    static void leavesRatesUnchangedWhenResponseIsMalformed() {
        Map<String, Decimal> originalRates = getActiveRates();
        runRefresh(200, 'not-json');
        assertRatesUnchanged(originalRates);
    }

    @IsTest
    static void leavesRatesUnchangedWhenResponseHasNoRates() {
        Map<String, Decimal> originalRates = getActiveRates();
        runRefresh(200, '{"base":"EUR","rates":{}}');
        assertRatesUnchanged(originalRates);
    }

    @IsTest
    static void leavesRatesUnchangedWhenOrgBaseRateIsMissing() {
        Map<String, Decimal> originalRates = getActiveRates();
        runRefresh(200, '{"base":"ZZZ","rates":{"ZZZ":1}}');
        assertRatesUnchanged(originalRates);
    }

    @IsTest
    static void schedulerCanBeRegistered() {
        Test.setMock(HttpCalloutMock.class, new CurrencyRatesMock(401, '{"error":"Unauthorized"}'));
        Test.startTest();
        String jobId = System.schedule(
            'CurrencyUpdaterTestJob',
            '0 0 0 1 1 ? 2099',
            new CurrencyUpdater()
        );
        Test.stopTest();

        System.assertNotEquals(null, jobId);
    }
}
