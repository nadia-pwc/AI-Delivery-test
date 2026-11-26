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
        Test.setMock(HttpCalloutMock.class, new CurrencyRatesMock(200, responseBody));

        Test.startTest();
        CurrencyUpdater.updateRates();
        Test.stopTest();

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
    static void leavesRatesUnchangedWhenApiReturnsHttpError() {
        Map<String, Decimal> originalRates = new Map<String, Decimal>();
        for (CurrencyType currency : [
            SELECT IsoCode, ConversionRate
            FROM CurrencyType
            WHERE IsActive = true
        ]) {
            originalRates.put(currency.IsoCode, currency.ConversionRate);
        }
        Test.setMock(
            HttpCalloutMock.class,
            new CurrencyRatesMock(401, '{"error":"Unauthorized"}')
        );

        Test.startTest();
        CurrencyUpdater.updateRates();
        Test.stopTest();

        for (CurrencyType currency : [
            SELECT IsoCode, ConversionRate
            FROM CurrencyType
            WHERE IsActive = true
        ]) {
            System.assertEquals(originalRates.get(currency.IsoCode), currency.ConversionRate);
        }
    }

    @IsTest
    static void schedulerCanBeRegistered() {
        Test.setMock(
            HttpCalloutMock.class,
            new CurrencyRatesMock(401, '{"error":"Unauthorized"}')
        );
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
