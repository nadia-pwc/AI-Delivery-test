@IsTest
private class CurrencyUpdaterTest {
    private static final String RATES_ENDPOINT = 'callout:CurrencyAPI/latest';
    private static final String ORG_API_PREFIX = 'callout:SalesforceOrgAPI/services/data/v68.0';

    private class CurrencyApiMock implements HttpCalloutMock {
        private Integer ratesStatus;
        private String ratesBody;
        private Integer queryStatus;
        private String queryBody;
        private Integer updateStatus;
        private String updateBody;
        private Integer queryCount = 0;
        private Integer updateCount = 0;
        private String updateRequestBody;
        private Boolean throwOnRatesCall = false;

        CurrencyApiMock(String ratesBody, String queryBody) {
            this.ratesStatus = 200;
            this.ratesBody = ratesBody;
            this.queryStatus = 200;
            this.queryBody = queryBody;
            this.updateStatus = 200;
        }

        public HttpResponse respond(HttpRequest request) {
            if (request.getEndpoint() == RATES_ENDPOINT) {
                System.assertEquals('GET', request.getMethod());
                if (throwOnRatesCall) {
                    throw new CalloutException('Mocked connection failure');
                }
                return makeResponse(ratesStatus, ratesBody);
            }
            if (request.getEndpoint().startsWith(ORG_API_PREFIX + '/query/')) {
                System.assertEquals('GET', request.getMethod());
                queryCount++;
                return makeResponse(queryStatus, queryBody);
            }
            if (request.getEndpoint() == ORG_API_PREFIX + '/composite/sobjects/CurrencyType') {
                System.assertEquals('PATCH', request.getMethod());
                updateCount++;
                updateRequestBody = request.getBody();
                if (updateBody != null) {
                    return makeResponse(updateStatus, updateBody);
                }
                Map<String, Object> requestPayload =
                    (Map<String, Object>) JSON.deserializeUntyped(request.getBody());
                List<Object> requestedRecords = (List<Object>) requestPayload.get('records');
                List<Object> results = new List<Object>();
                for (Integer i = 0; i < requestedRecords.size(); i++) {
                    results.add(new Map<String, Object>{
                        'success' => true,
                        'errors' => new List<Object>()
                    });
                }
                return makeResponse(updateStatus, JSON.serialize(results));
            }
            return makeResponse(404, '{"error":"Unexpected mock endpoint"}');
        }

        private HttpResponse makeResponse(Integer status, String body) {
            HttpResponse response = new HttpResponse();
            response.setStatusCode(status);
            response.setHeader('Content-Type', 'application/json');
            response.setBody(body);
            return response;
        }
    }

    private static String buildQueryResponse(List<Object> records) {
        return JSON.serialize(new Map<String, Object>{
            'done' => true,
            'records' => records
        });
    }

    private static List<Object> standardCurrencyRecords() {
        return new List<Object>{
            new Map<String, Object>{
                'Id' => 'a01000000000001AAA',
                'IsoCode' => 'USD',
                'ConversionRate' => 1,
                'IsActive' => true,
                'IsCorporate' => true
            },
            new Map<String, Object>{
                'Id' => 'a01000000000002AAA',
                'IsoCode' => 'EUR',
                'ConversionRate' => 1,
                'IsActive' => true,
                'IsCorporate' => false
            }
        };
    }

    private static String standardRatesResponse() {
        return '{"success":true,"base":"EUR","rates":{"EUR":1,"USD":1.25}}';
    }

    private static CurrencyApiMock runRefresh(CurrencyApiMock mock) {
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        CurrencyUpdater.updateRates();
        Test.stopTest();
        return mock;
    }

    @IsTest
    static void updatesRatesRelativeToCorporateCurrency() {
        CurrencyApiMock mock = runRefresh(new CurrencyApiMock(
            standardRatesResponse(),
            buildQueryResponse(standardCurrencyRecords())
        ));

        System.assertEquals(1, mock.queryCount);
        System.assertEquals(1, mock.updateCount);

        Map<String, Object> requestPayload =
            (Map<String, Object>) JSON.deserializeUntyped(mock.updateRequestBody);
        System.assertEquals(true, requestPayload.get('allOrNone'));
        List<Object> updatedRecords = (List<Object>) requestPayload.get('records');
        System.assertEquals(1, updatedRecords.size());

        Map<String, Object> updatedCurrency = (Map<String, Object>) updatedRecords[0];
        System.assertEquals('a01000000000002AAA', updatedCurrency.get('Id'));
        System.assertEquals(0.8, Decimal.valueOf(String.valueOf(updatedCurrency.get('ConversionRate'))));
    }

    @IsTest
    static void skipsUpdateWhenRatesAreAlreadyCurrent() {
        List<Object> records = standardCurrencyRecords();
        ((Map<String, Object>) records[1]).put('ConversionRate', 0.8);
        CurrencyApiMock mock = runRefresh(new CurrencyApiMock(
            standardRatesResponse(),
            buildQueryResponse(records)
        ));

        System.assertEquals(0, mock.updateCount);
    }

    @IsTest
    static void handlesHttpErrorWithoutThrowing() {
        CurrencyApiMock mock = new CurrencyApiMock(
            '{"error":"Unauthorized"}',
            buildQueryResponse(standardCurrencyRecords())
        );
        mock.ratesStatus = 401;

        runRefresh(mock);

        System.assertEquals(0, mock.queryCount);
        System.assertEquals(0, mock.updateCount);
    }

    @IsTest
    static void handlesApiReportedFailureWithoutThrowing() {
        CurrencyApiMock mock = runRefresh(new CurrencyApiMock(
            '{"success":false,"error":{"code":101}}',
            buildQueryResponse(standardCurrencyRecords())
        ));

        System.assertEquals(0, mock.queryCount);
        System.assertEquals(0, mock.updateCount);
    }

    @IsTest
    static void handlesMalformedRatesResponseWithoutThrowing() {
        CurrencyApiMock mock = runRefresh(new CurrencyApiMock(
            'not-json',
            buildQueryResponse(standardCurrencyRecords())
        ));

        System.assertEquals(0, mock.queryCount);
        System.assertEquals(0, mock.updateCount);
    }

    @IsTest
    static void handlesMissingCurrencyRateWithoutPartialUpdate() {
        CurrencyApiMock mock = runRefresh(new CurrencyApiMock(
            '{"base":"EUR","rates":{"EUR":1}}',
            buildQueryResponse(standardCurrencyRecords())
        ));

        System.assertEquals(0, mock.updateCount);
    }

    @IsTest
    static void handlesSalesforceQueryErrorWithoutThrowing() {
        CurrencyApiMock mock = new CurrencyApiMock(
            standardRatesResponse(),
            buildQueryResponse(standardCurrencyRecords())
        );
        mock.queryStatus = 403;
        mock.queryBody = '{"message":"Forbidden"}';

        runRefresh(mock);

        System.assertEquals(1, mock.queryCount);
        System.assertEquals(0, mock.updateCount);
    }

    @IsTest
    static void handlesMissingCorporateCurrencyRateWithoutUpdating() {
        List<Object> records = standardCurrencyRecords();
        ((Map<String, Object>) records[0]).put('IsCorporate', false);
        CurrencyApiMock mock = runRefresh(new CurrencyApiMock(
            standardRatesResponse(),
            buildQueryResponse(records)
        ));

        System.assertEquals(0, mock.updateCount);
    }

    @IsTest
    static void handlesUpdateApiErrorWithoutThrowing() {
        CurrencyApiMock mock = new CurrencyApiMock(
            standardRatesResponse(),
            buildQueryResponse(standardCurrencyRecords())
        );
        mock.updateStatus = 400;
        mock.updateBody = '{"message":"Update rejected"}';

        runRefresh(mock);

        System.assertEquals(1, mock.updateCount);
    }

    @IsTest
    static void handlesCalloutExceptionWithoutThrowing() {
        CurrencyApiMock mock = new CurrencyApiMock(
            standardRatesResponse(),
            buildQueryResponse(standardCurrencyRecords())
        );
        mock.throwOnRatesCall = true;

        runRefresh(mock);

        System.assertEquals(0, mock.queryCount);
        System.assertEquals(0, mock.updateCount);
    }

    @IsTest
    static void schedulerCanBeRegistered() {
        CurrencyApiMock mock = new CurrencyApiMock(
            '{"error":"Unauthorized"}',
            buildQueryResponse(standardCurrencyRecords())
        );
        mock.ratesStatus = 401;
        Test.setMock(HttpCalloutMock.class, mock);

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
