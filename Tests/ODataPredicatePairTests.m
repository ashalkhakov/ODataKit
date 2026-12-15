// The client's ODataPredicateTranslator and the server's
// ODataPredicateBuilder, each against the other, over the same rows.
// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// Both ways:
//   - what a client fetches: predicate -> $filter -> predicate, the two
//     predicates selecting the same rows;
//   - what a service reads: $filter -> predicate -> $filter -> predicate,
//     the same.
// Rows, not text: tolower(Name) eq 'chai' comes back as name ==[c] 'chai',
// and writes back as tolower(ProductName) eq 'chai', and all of them are
// the same question. Each case runs over an in-memory store, SQLite, and
// FreeCoreData's SQL backends where they are linked and given a server
// (below), and writes both OData 4.0 and 4.01; the rows it should select
// are the in-memory store's for the predicate it starts from (Apple's
// SQLite store does not take ALL).
//
// The SQL backends: CD_TEST_POSTGRES_URL and CD_TEST_MYSQL_URL, as
// FreeCoreData's own suites name them; each backend's library is loaded
// from the library path
// (make -C Tests run-tests FREECOREDATA_BACKENDS=<FreeCoreData>/Backends). Each store gets a schema of its own, dropped after the
// test. A URL whose backend cannot be loaded is a failure, not a skip.
//
// A $filter the service reads and the client cannot write is listed, with
// why (and "4.0: " before the why for one it cannot write in 4.0 only): the
// test checks that the client refuses it cleanly, and fails when it no
// longer does, so the list stays true.

#import <XCTest/XCTest.h>
#import <dlfcn.h>
#import "OISCatalogModel.h"

// FreeCoreData's CDSQLStore, where a backend is loaded: the store and its
// schema, dropped.
@interface NSPersistentStore (OISPairSQLStore)
+ (BOOL)destroyStoreAtURL:(NSURL *)url options:(NSDictionary *)options error:(NSError **)error;
@end

// A SQL backend's library from its class name: the makefile says how the
// platform names it (CDPostgreSQLStore-0.dll on Windows).
#ifndef OIS_STORE_LIBRARY_FORMAT
#define OIS_STORE_LIBRARY_FORMAT @"lib%@.so"
#endif

// The stores each case runs over: the store type, and for a SQL backend
// its class name, the variable that holds its server's URL, and its
// library.
static NSArray<NSArray<NSString *> *> *OISPairSQLBackends(void)
{
  return @[ @[ @"CDPostgreSQLStore", @"CD_TEST_POSTGRES_URL", [NSString stringWithFormat:OIS_STORE_LIBRARY_FORMAT, @"CDPostgreSQLStore"] ],
            @[ @"CDMySQLStore", @"CD_TEST_MYSQL_URL", [NSString stringWithFormat:OIS_STORE_LIBRARY_FORMAT, @"CDMySQLStore"] ] ];
}

static NSAttributeDescription *OISPairAttribute(NSString *name, NSAttributeType type)
{
  NSAttributeDescription *attribute = [[NSAttributeDescription alloc] init];
  attribute.name = name;
  attribute.attributeType = type;
  attribute.optional = ![name isEqualToString:@"id"];
  return attribute;
}

// Employees, managers among them, each with a manager and reports. One
// model, so that its entities are the same in every store's predicates.
static NSManagedObjectModel *OISMakeStaffModel(void);
static NSManagedObjectModel *OISStaffModel(void)
{
  static NSManagedObjectModel *model;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    model = OISMakeStaffModel();
  });
  return model;
}

static NSManagedObjectModel *OISMakeStaffModel(void)
{
  NSEntityDescription *employee = [[NSEntityDescription alloc] init];
  employee.name = @"Employee";
  employee.managedObjectClassName = @"NSManagedObject";
  employee.userInfo = @{ @"OData.type": @"Default.Employee", @"OData.entitySet": @"Employees" };
  NSEntityDescription *manager = [[NSEntityDescription alloc] init];
  manager.name = @"Manager";
  manager.managedObjectClassName = @"NSManagedObject";
  manager.userInfo = @{ @"OData.type": @"Default.Manager" };
  NSAttributeDescription *identifier = OISPairAttribute(@"id", NSInteger32AttributeType);
  identifier.userInfo = @{ @"OData.key": @"YES" };
  NSRelationshipDescription *boss = [[NSRelationshipDescription alloc] init];
  boss.name = @"manager";
  boss.destinationEntity = employee;
  boss.maxCount = 1;
  boss.optional = YES;
  NSRelationshipDescription *reports = [[NSRelationshipDescription alloc] init];
  reports.name = @"reports";
  reports.destinationEntity = employee;
  reports.optional = YES;
  boss.inverseRelationship = reports;
  reports.inverseRelationship = boss;
  employee.properties = @[ identifier, OISPairAttribute(@"name", NSStringAttributeType), OISPairAttribute(@"hired", NSDateAttributeType), boss, reports ];
  manager.properties = @[ OISPairAttribute(@"budget", NSDecimalAttributeType) ];
  employee.subentities = @[ manager ];
  NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
  model.entities = @[ employee, manager ];
  return model;
}

// Counts the groupings a service asks the store for.
@interface OISPairGroupingHandler : ODataEntitySetHandler
@property (nonatomic) NSUInteger groupings;
@end

@implementation OISPairGroupingHandler
- (NSArray *)groupedRowsForFetchRequest:(NSFetchRequest *)fetchRequest request:(ODataRequest *)request reply:(ODataReply *)reply
{
  self.groupings++;
  return [super groupedRowsForFetchRequest:fetchRequest request:request reply:reply];
}
@end

// Signals when an exchange finishes.
// (An ivar: a dispatch object is an Objective-C object on Apple only.)
@interface OISPairWaiter : NSObject
- (BOOL)waitForExchange;
@end

@implementation OISPairWaiter {
  dispatch_semaphore_t _finished;
}
- (instancetype)init
{
  if ((self = [super init])) _finished = dispatch_semaphore_create(0);
  return self;
}
- (void)exchangeDidFinish:(ODataExchange *)exchange
{
  dispatch_semaphore_signal(_finished);
}
- (BOOL)waitForExchange
{
  return dispatch_semaphore_wait(_finished, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))) == 0;
}
@end

// Whether a store asks its database inside a value, where the model says
// how it is kept (an array's elements, a composite's coordinates): the SQL
// stores of a FreeCoreData that has both. Apple's has none that does.
static BOOL OISPairAsksInside(NSManagedObjectContext *context)
{
  NSPersistentStore *store = context.persistentStoreCoordinator.persistentStores.firstObject;
  return NSClassFromString(@"NSCompositeAttributeDescription") && [store respondsToSelector:NSSelectorFromString(@"_answersFetchRequestInDatabase:")];
}

// A point's composite attribute: its latitude, longitude and altitude, each
// a column; nil where this Core Data has no composite attributes.
static NSAttributeDescription *OISPairComposite(NSString *name)
{
  Class composite = NSClassFromString(@"NSCompositeAttributeDescription");
  if (!composite) return nil;
  NSAttributeDescription *attribute = [[composite alloc] init];
  attribute.name = name;
  attribute.optional = YES;
  NSMutableArray *elements = [NSMutableArray array];
  for (NSString *element in @[ @"latitude", @"longitude", @"altitude" ]) [elements addObject:OISPairAttribute(element, NSDoubleAttributeType)];
  [attribute setValue:elements forKey:@"elements"];
  return attribute;
}

// Places, each where it is: a Transformable attribute holding an
// ODataGeographyPoint, kept through its own transformer; or a composite
// attribute of its coordinates (nil where there are none).
static NSManagedObjectModel *OISPairPlacesModel(BOOL composite)
{
  NSEntityDescription *place = [[NSEntityDescription alloc] init];
  place.name = @"Place";
  place.managedObjectClassName = @"NSManagedObject";
  place.userInfo = @{ ODataUserInfoEntitySet: @"Places" };
  NSAttributeDescription *identifier = OISPairAttribute(@"id", NSInteger32AttributeType);
  identifier.userInfo = @{ @"OData.property": @"PlaceID", @"OData.key": @"YES" };
  NSAttributeDescription *location = composite ? OISPairComposite(@"location") : OISPairAttribute(@"location", NSTransformableAttributeType);
  if (!location) return nil;
  if (!composite) location.valueTransformerName = ODataGeographyPointTransformerName;
  location.userInfo = @{ ODataUserInfoType: @"Edm.GeographyPoint" };
  place.properties = @[ identifier, OISPairAttribute(@"name", NSStringAttributeType), location ];
  NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
  model.entities = @[ place ];
  return model;
}

// A GET of a service over a context's store: the response's JSON, or its
// status when it is not 200.
static id OISPairGET(ODataService *service, NSString *path)
{
  NSString *encoded = [path stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
  NSURL *url = [NSURL URLWithString:[@"http://example.test/odata/" stringByAppendingString:encoded]];
  OISPairWaiter *waiter = [[OISPairWaiter alloc] init];
  ODataExchange *exchange = [[ODataExchange alloc] initWithRequest:[NSURLRequest requestWithURL:url] target:waiter action:@selector(exchangeDidFinish:)];
  [service startExchange:exchange];
  if (![waiter waitForExchange]) return @"timed out";
  NSInteger status = ((NSHTTPURLResponse *)exchange.URLResponse).statusCode;
  if (status != 200) return [NSString stringWithFormat:@"%ld %@", (long)status, [[NSString alloc] initWithData:exchange.data encoding:NSUTF8StringEncoding]];
  return [NSJSONSerialization JSONObjectWithData:exchange.data options:0 error:NULL];
}

// A request with a JSON body: the response's status.
static NSInteger OISPairSend(ODataService *service, NSString *method, NSString *path, NSDictionary *body)
{
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[@"http://example.test/odata/" stringByAppendingString:path]]];
  request.HTTPMethod = method;
  request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
  [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  OISPairWaiter *waiter = [[OISPairWaiter alloc] init];
  ODataExchange *exchange = [[ODataExchange alloc] initWithRequest:request target:waiter action:@selector(exchangeDidFinish:)];
  [service startExchange:exchange];
  if (![waiter waitForExchange]) return 0;
  return ((NSHTTPURLResponse *)exchange.URLResponse).statusCode;
}

// Notes, each with its lists: Transformable attributes holding arrays,
// their OData.type a Collection(...); marked, as FreeCoreData's SQL stores
// want them to ask inside one (CDArrayElementType).
static NSManagedObjectModel *OISPairNotesModel(BOOL marked)
{
  NSEntityDescription *note = [[NSEntityDescription alloc] init];
  note.name = @"Note";
  note.managedObjectClassName = @"NSManagedObject";
  note.userInfo = @{ @"OData.entitySet": @"Notes" };
  NSAttributeDescription *identifier = OISPairAttribute(@"id", NSInteger32AttributeType);
  identifier.userInfo = @{ @"OData.key": @"YES", @"OData.property": @"NoteID" };
  NSMutableArray *properties = [NSMutableArray arrayWithObjects:identifier, OISPairAttribute(@"title", NSStringAttributeType), nil];
  NSDictionary *lists = @{ @"tags": @"Collection(Edm.String)", @"scores": @"Collection(Edm.Int64)", @"ratios": @"Collection(Edm.Double)",
                           @"flags": @"Collection(Edm.Boolean)", @"dates": @"Collection(Edm.DateTimeOffset)" };
  NSDictionary *kept = @{ @"tags": @"String", @"scores": @"Integer 64", @"ratios": @"Double", @"flags": @"Boolean", @"dates": @"Date" };
  for (NSString *name in [lists.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
    NSAttributeDescription *list = OISPairAttribute(name, NSTransformableAttributeType);
    list.valueTransformerName = @"NSSecureUnarchiveFromData";
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithDictionary:@{ @"OData.type": lists[name] }];
    if (marked) info[@"CDArrayElementType"] = kept[name];
    list.userInfo = info;
    [properties addObject:list];
  }
  note.properties = properties;
  NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
  model.entities = @[ note ];
  return model;
}

@interface ODataPredicatePairTests : XCTestCase
@end

@implementation ODataPredicatePairTests {
  ODataPropertyMapper *_mapper;
  NSMutableArray<NSURL *> *_files;
  NSMutableArray<NSArray *> *_schemas;  // class, URL, options
}

- (void)setUp
{
  [super setUp];
  _mapper = [[ODataPropertyMapper alloc] init];
  _files = [NSMutableArray array];
  _schemas = [NSMutableArray array];
}

- (void)tearDown
{
  for (NSURL *url in _files) {
    for (NSString *suffix in @[ @"", @"-wal", @"-shm" ]) {
      [[NSFileManager defaultManager] removeItemAtPath:[url.path stringByAppendingString:suffix] error:NULL];
    }
  }
  for (NSArray *schema in _schemas) {
    NSError *error = nil;
    if (![schema[0] destroyStoreAtURL:schema[1] options:schema[2] error:&error]) NSLog(@"could not drop %@: %@", schema[2], error);
  }
  [super tearDown];
}

#pragma mark Rows

// In-memory first: it is what the others are compared with.
- (NSArray<NSString *> *)storeTypes
{
  NSMutableArray *types = [NSMutableArray arrayWithObjects:NSInMemoryStoreType, NSSQLiteStoreType, nil];
  NSDictionary *environment = [[NSProcessInfo processInfo] environment];
  NSArray *wanted = [OISPairSQLBackends() filteredArrayUsingPredicate:
                       [NSPredicate predicateWithBlock:^BOOL(NSArray *backend, NSDictionary *bindings) {
                         return [environment[backend[1]] length] > 0;
                       }]];
  for (NSArray *backend in wanted) {
    if (!NSClassFromString(backend[0]) && !dlopen([backend[2] UTF8String], RTLD_NOW | RTLD_GLOBAL)) {
      XCTFail(@"%@ is set, but %@ cannot be loaded (FREECOREDATA_BACKENDS): %s", backend[1], backend[2], dlerror());
      continue;
    }
    [NSPersistentStoreCoordinator registerStoreClass:NSClassFromString(backend[0]) forStoreType:backend[0]];
    [types addObject:backend[0]];
  }
  return types;
}

- (NSManagedObjectContext *)contextForModel:(NSManagedObjectModel *)model storeType:(NSString *)storeType
{
  NSPersistentStoreCoordinator *coordinator = [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];
  NSURL *url = nil;
  NSDictionary *options = nil;
  NSString *variable = nil;
  for (NSArray *backend in OISPairSQLBackends()) {
    if ([backend[0] isEqualToString:storeType]) variable = backend[1];
  }
  if (variable) {
    // Short: PostgreSQL cuts identifiers at 63 bytes, MySQL at 64.
    static NSUInteger counter = 0;
    url = [NSURL URLWithString:[[NSProcessInfo processInfo] environment][variable]];
    options = @{ @"CDSQLStoreSchemaName": [NSString stringWithFormat:@"oispair_%d_%lu",
                                           (int)[[NSProcessInfo processInfo] processIdentifier], (unsigned long)++counter] };
    [_schemas addObject:@[ NSClassFromString(storeType), url, options ]];
  } else if (![storeType isEqualToString:NSInMemoryStoreType]) {
    url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[[NSProcessInfo processInfo] globallyUniqueString]]];
    [_files addObject:url];
  }
  NSError *error = nil;
  NSPersistentStore *store = [coordinator addPersistentStoreWithType:storeType configuration:nil URL:url options:options error:&error];
  XCTAssertNotNil(store, @"%@ at %@: %@", storeType, url, error);
  NSManagedObjectContext *context = [[NSManagedObjectContext alloc] init];
  context.persistentStoreCoordinator = coordinator;
  return context;
}

- (NSManagedObject *)insert:(NSString *)entity into:(NSManagedObjectContext *)context values:(NSDictionary *)values
{
  NSManagedObject *object = [NSEntityDescription insertNewObjectForEntityForName:entity inManagedObjectContext:context];
  for (NSString *key in values) {
    id value = values[key];
    if ([value isKindOfClass:[NSArray class]]) {
      [[object mutableSetValueForKey:key] addObjectsFromArray:value];
    } else if (value != [NSNull null]) {
      [object setValue:value forKey:key];
    }
  }
  return object;
}

// Products with nulls, mixed case, no category, several suppliers or none.
- (NSManagedObjectContext *)catalogIn:(NSString *)storeType
{
  NSManagedObjectContext *context = [self contextForModel:OISCatalogModel() storeType:storeType];
  NSManagedObject *beverages = [self insert:@"Category" into:context values:@{ @"id": @1, @"name": @"Beverages" }];
  NSManagedObject *condiments = [self insert:@"Category" into:context values:@{ @"id": @2, @"name": @"Condiments" }];
  [self insert:@"Category" into:context values:@{ @"id": @3, @"name": @"Produce" }];
  NSManagedObject *exotic = [self insert:@"Supplier" into:context values:@{ @"id": @1, @"companyName": @"Exotic Liquids", @"city": @"London", @"country": @"UK" }];
  NSManagedObject *cajun = [self insert:@"Supplier" into:context values:@{ @"id": @2, @"companyName": @"New Orleans Cajun Delights", @"city": @"New Orleans", @"country": @"USA" }];
  NSManagedObject *tokyo = [self insert:@"Supplier" into:context values:@{ @"id": @3, @"companyName": @"Tokyo Traders", @"city": @"Tokyo", @"country": @"Japan" }];
  NSArray *rows = @[
    @[ @1, @"Chai", @"18", @NO, beverages, @[ exotic ], @"10 boxes x 20 bags" ],
    @[ @2, @"Chang", @"19", @NO, beverages, @[ exotic ], @"24 - 12 oz bottles" ],
    @[ @3, @"Aniseed Syrup", @"10", @NO, condiments, @[ exotic ], [NSNull null] ],
    @[ @4, @"Chef Anton's Cajun Seasoning", @"22", @NO, condiments, @[ cajun ], @"48 - 6 oz jars" ],
    @[ @5, @"Chef Anton's Gumbo Mix", @"21.35", @YES, condiments, @[ cajun ], [NSNull null] ],
    @[ @6, @"Ikura", @"31", @NO, [NSNull null], @[ tokyo, exotic ], @"12 - 200 ml jars" ],
    @[ @7, @"chai latte", @"4.5", [NSNull null], beverages, @[], [NSNull null] ],
    @[ @8, @"Mystery", [NSNull null], @YES, [NSNull null], @[], [NSNull null] ],
    @[ @9, @" Pavlova ", @"17.45", @NO, condiments, @[ tokyo ], @"32 - 500 g boxes" ],
  ];
  for (NSArray *row in rows) {
    [self insert:@"Product" into:context values:@{
      @"id": row[0], @"name": row[1],
      @"unitPrice": row[2] == [NSNull null] ? row[2] : [NSDecimalNumber decimalNumberWithString:row[2]],
      @"discontinued": row[3], @"category": row[4], @"suppliers": row[5], @"quantityPerUnit": row[6] }];
  }
  NSError *error = nil;
  XCTAssertTrue([context save:&error], @"%@", error);
  [context reset];
  return context;
}

- (NSManagedObjectContext *)staffIn:(NSString *)storeType
{
  NSManagedObjectContext *context = [self contextForModel:OISStaffModel() storeType:storeType];
  NSManagedObject *ann = [self insert:@"Manager" into:context values:@{ @"id": @1, @"name": @"Ann", @"budget": [NSDecimalNumber decimalNumberWithString:@"5000"],
                                                                        @"hired": ODataDateFromString(@"2019-06-01T09:00:00Z") }];
  NSManagedObject *bob = [self insert:@"Manager" into:context values:@{ @"id": @2, @"name": @"Bob", @"budget": [NSDecimalNumber decimalNumberWithString:@"800"],
                                                                        @"manager": ann, @"hired": ODataDateFromString(@"2024-12-31T23:30:00Z") }];
  [self insert:@"Employee" into:context values:@{ @"id": @3, @"name": @"Cy", @"manager": bob, @"hired": ODataDateFromString(@"2025-01-01T00:00:00Z") }];
  [self insert:@"Employee" into:context values:@{ @"id": @4, @"name": @"Di", @"manager": bob }];
  NSError *error = nil;
  XCTAssertTrue([context save:&error], @"%@", error);
  [context reset];
  return context;
}

- (NSArray *)idsOf:(NSString *)entity where:(NSPredicate *)predicate in:(NSManagedObjectContext *)context
{
  NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:entity];
  fetch.predicate = predicate;
  NSError *error = nil;
  NSArray *objects = nil;
  @try {
    objects = [context executeFetchRequest:fetch error:&error];
  } @catch (NSException *exception) {
    return @[ [NSString stringWithFormat:@"raised %@", exception.reason] ];
  }
  if (!objects) return @[ [NSString stringWithFormat:@"failed %@", error] ];
  return [[objects valueForKey:@"id"] sortedArrayUsingSelector:@selector(compare:)];
}

#pragma mark The two sides

- (ODataPredicateBuilder *)builderForModel:(NSManagedObjectModel *)model
{
  ODataPredicateBuilder *builder = [[ODataPredicateBuilder alloc] initWithMapper:_mapper];
  NSMutableDictionary *types = [NSMutableDictionary dictionary];
  for (NSEntityDescription *entity in model.entities) {
    NSString *name = [_mapper qualifiedTypeForEntity:entity];
    if (name) types[name] = entity;
  }
  builder.entitiesByTypeName = types;
  return builder;
}

- (NSString *)write:(NSPredicate *)predicate entity:(NSEntityDescription *)entity version:(NSString *)version error:(NSError **)error
{
  ODataPredicateTranslator *translator = [[ODataPredicateTranslator alloc] initWithMapper:_mapper entity:entity];
  translator.version = version;
  translator.writesAggregates = YES;  // as ODataService has it
  return [translator translatePredicate:predicate error:error];
}

// With the context the rows are read from, for the span of month() and
// the rest.
- (NSPredicate *)read:(NSString *)filter entity:(NSEntityDescription *)entity context:(NSManagedObjectContext *)context error:(NSError **)error
{
  ODataExpression *expression = [ODataExpression expressionWithString:filter error:error];
  if (!expression) return nil;
  return [[self builderForModel:entity.managedObjectModel] predicateForExpression:expression entity:entity aliases:nil
                                                                           context:context error:error];
}

// predicate -> $filter -> predicate: the same rows.
- (void)assertClientPredicates:(NSArray *)formats entity:(NSString *)entityName contexts:(NSArray *)contexts
{
  NSManagedObjectContext *reference = contexts.firstObject;
  for (NSManagedObjectContext *context in contexts) {
    NSEntityDescription *entity = context.persistentStoreCoordinator.managedObjectModel.entitiesByName[entityName];
    NSString *store = ((NSPersistentStore *)context.persistentStoreCoordinator.persistentStores.firstObject).type;
    for (id format in formats) {
      @try {
        [self assertClientPredicate:format entity:entity entityName:entityName store:store context:context reference:reference];
      } @catch (NSException *exception) {
        XCTFail(@"%@: %@ raised %@: %@", store, format, exception.name, exception.reason);
      }
    }
  }
}

- (void)assertClientPredicate:(id)format entity:(NSEntityDescription *)entity entityName:(NSString *)entityName store:(NSString *)store
                      context:(NSManagedObjectContext *)context reference:(NSManagedObjectContext *)reference
{
  NSPredicate *predicate = [format isKindOfClass:[NSPredicate class]] ? format : [NSPredicate predicateWithFormat:format];
  NSArray *expected = [self idsOf:entityName where:predicate in:reference];
  for (NSString *version in @[ @"4.0", @"4.01" ]) {
    NSError *error = nil;
    NSString *filter = [self write:predicate entity:entity version:version error:&error];
    if (!filter) {
      XCTFail(@"%@ %@: the client cannot write %@: %@", store, version, format, error);
      continue;
    }
    NSPredicate *read = [self read:filter entity:entity context:context error:&error];
    if (!read) {
      XCTFail(@"%@ %@: the service cannot read %@ (from %@): %@", store, version, filter, format, error);
      continue;
    }
    NSArray *got = [self idsOf:entityName where:read in:context];
    XCTAssertEqualObjects(got, expected, @"%@ %@: %@ -> %@ -> %@", store, version, format, filter, read);
  }
}

// $filter -> predicate -> $filter -> predicate: the same rows. What the
// client cannot write, it refuses, as the list says.
- (void)assertServiceFilters:(NSArray<NSString *> *)filters clientCannotWrite:(NSDictionary<NSString *, NSString *> *)gaps
                      entity:(NSString *)entityName contexts:(NSArray *)contexts
{
  NSManagedObjectContext *reference = contexts.firstObject;
  for (NSManagedObjectContext *context in contexts) {
    NSEntityDescription *entity = context.persistentStoreCoordinator.managedObjectModel.entitiesByName[entityName];
    NSString *store = ((NSPersistentStore *)context.persistentStoreCoordinator.persistentStores.firstObject).type;
    for (NSString *filter in [filters arrayByAddingObjectsFromArray:gaps.allKeys]) {
      NSError *error = nil;
      NSPredicate *read = [self read:filter entity:entity context:context error:&error];
      if (!read) {
        XCTFail(@"%@: the service cannot read %@: %@", store, filter, error);
        continue;
      }
      NSArray *expected = [self idsOf:entityName where:read in:reference];
      XCTAssertEqualObjects([self idsOf:entityName where:read in:context], expected, @"%@: %@ read as %@", store, filter, read);
      for (NSString *version in @[ @"4.0", @"4.01" ]) {
        NSString *written = [self write:read entity:entity version:version error:&error];
        BOOL gap = gaps[filter] && (![gaps[filter] hasPrefix:@"4.0: "] || [version isEqualToString:@"4.0"]);
        if (gap) {
          XCTAssertNil(written, @"%@ %@: the client now writes %@ (%@), which the list says it cannot (%@): take it off the list",
                       store, version, filter, written, gaps[filter]);
          if (!written) XCTAssertNotNil(error, @"%@: a refusal says why", filter);
          continue;
        }
        if (!written) {
          XCTFail(@"%@ %@: the client cannot write %@ (read as %@): %@", store, version, filter, read, error);
          continue;
        }
        NSPredicate *again = [self read:written entity:entity context:context error:&error];
        if (!again) {
          XCTFail(@"%@ %@: the service cannot read what the client wrote, %@ (from %@): %@", store, version, written, filter, error);
          continue;
        }
        XCTAssertEqualObjects([self idsOf:entityName where:again in:context], expected, @"%@ %@: %@ -> %@ -> %@", store, version, filter, read, written);
      }
    }
  }
}

- (NSArray *)catalogs
{
  NSMutableArray *contexts = [NSMutableArray array];
  for (NSString *type in [self storeTypes]) [contexts addObject:[self catalogIn:type]];
  return contexts;
}

- (NSArray *)staffs
{
  NSMutableArray *contexts = [NSMutableArray array];
  for (NSString *type in [self storeTypes]) [contexts addObject:[self staffIn:type]];
  return contexts;
}

#pragma mark Cases

// What the service plans for a query: whether the store filters, and sorts.
- (NSString *)planOf:(NSString *)query by:(ODataService *)service
{
  service.explains = YES;
  id got = OISPairGET(service, [@"$explain/" stringByAppendingString:query]);
  service.explains = NO;
  return [got isKindOfClass:[NSDictionary class]] ? got[@"physical"] : [got description];
}

// Points kept by every store and read back whole, as an archive and as
// coordinates; geo.distance filters and orders the same over each: measured
// here, or by a store that keeps the coordinates and says it does.
- (void)testGeographyPointsInEveryStore
{
  NSString *seattle = @"geography'SRID=4326;POINT(-122.3321 47.6062)'";
  NSDictionary *expected = @{
    @"$filter=geo.distance(Location, %@) lt 200000&$orderby=PlaceID": @[ @1, @3 ],
    @"$filter=geo.distance(Location, %@) gt 200000 and Name ne 'Sydney'&$orderby=PlaceID": @[ @2 ],
    @"$filter=geo.distance(Location, %@) eq null": @[ @4 ],
    @"$filter=geo.distance(Location, %@) ne null and Name ne 'Sydney'&$orderby=PlaceID": @[ @1, @2, @3 ],
    @"$filter=not (geo.distance(Location, %@) lt 200000)&$orderby=PlaceID": @[ @2, @4, @5 ],
    @"$filter=geo.distance(Location, %@) lt 200000 or Name eq 'Nowhere'&$orderby=PlaceID": @[ @1, @3, @4 ],
    @"$filter=geo.distance(Location, %@) ne 0&$orderby=PlaceID": @[ @2, @3, @4, @5 ],
  };
  NSDictionary *ranked = @{
    @"$filter=Location ne null&$orderby=geo.distance(Location, %@) desc": @[ @5, @2, @3, @1 ],
    @"$orderby=geo.distance(Location, %@)&$top=3": @[ @4, @1, @3 ],
    @"$orderby=geo.distance(Location, %@)&$skip=1&$top=2": @[ @1, @3 ],
    @"$filter=geo.distance(Location, %@) lt 300000&$orderby=geo.distance(Location, %@) desc,Name&$top=2": @[ @2, @3 ],
    @"$orderby=Name desc,geo.distance(Location, %@)&$top=2": @[ @3, @5 ],
  };
  for (NSNumber *composite in @[ @NO, @YES ]) {
    NSManagedObjectModel *model = OISPairPlacesModel(composite.boolValue);
    if (!model) continue;
    for (NSString *storeType in [self storeTypes]) {
#if defined(__APPLE__)
      if (composite.boolValue && [storeType isEqualToString:NSInMemoryStoreType]) continue;  // it takes no composite attributes
#endif
      NSManagedObjectContext *context = [self contextForModel:model storeType:storeType];
      NSString *how = [NSString stringWithFormat:@"%@, %@", storeType, composite.boolValue ? @"composite" : @"archived"];
      ODataGeographyPoint *portland = [ODataGeographyPoint pointWithLatitude:45.5152 longitude:-122.6784 altitude:@15];
      id (^kept)(ODataGeographyPoint *) = ^id(ODataGeographyPoint *point) { return composite.boolValue ? (id)point.coordinates : point; };
      [self insert:@"Place" into:context values:@{ @"id": @1, @"name": @"Seattle", @"location": kept([ODataGeographyPoint pointWithLatitude:47.6062 longitude:-122.3321]) }];
      [self insert:@"Place" into:context values:@{ @"id": @2, @"name": @"Portland", @"location": kept(portland) }];
      [self insert:@"Place" into:context values:@{ @"id": @3, @"name": @"Vancouver", @"location": kept([ODataGeographyPoint pointWithLatitude:49.2827 longitude:-123.1207]) }];
      [self insert:@"Place" into:context values:@{ @"id": @4, @"name": @"Nowhere" }];
      [self insert:@"Place" into:context values:@{ @"id": @5, @"name": @"Sydney", @"location": kept([ODataGeographyPoint pointWithLatitude:-33.8688 longitude:151.2093]) }];
      NSError *error = nil;
      XCTAssertTrue([context save:&error], @"%@: %@", how, error);
      [context reset];
      // From the store, not this context's objects.
      NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:@"Place"];
      fetch.predicate = [NSPredicate predicateWithFormat:@"id == 2"];
      XCTAssertEqualObjects([[[context executeFetchRequest:fetch error:&error] firstObject] valueForKey:@"location"], kept(portland), @"%@: %@", how, error);
      [context reset];

      ODataService *service = [[ODataService alloc] initWithPersistentStoreCoordinator:context.persistentStoreCoordinator
                                                                           serviceRoot:[NSURL URLWithString:@"http://example.test/odata/"]];
      id two = OISPairGET(service, @"Places(2)");
      XCTAssertTrue([two isKindOfClass:[NSDictionary class]], @"%@: %@", how, two);
      if (![two isKindOfClass:[NSDictionary class]]) continue;
      XCTAssertEqualObjects(two[@"Location"], (@{ @"type": @"Point", @"coordinates": @[ @(-122.6784), @45.5152, @15 ] }), @"%@", how);
      BOOL asks = composite.boolValue && OISPairAsksInside(context);
      for (NSDictionary *queries in @[ expected, ranked ]) {
        for (NSString *format in queries) {
          NSString *query = [[format stringByReplacingOccurrencesOfString:@"%@" withString:seattle] stringByAppendingString:@"&$select=PlaceID"];
          id got = OISPairGET(service, [@"Places?" stringByAppendingString:query]);
          XCTAssertTrue([got isKindOfClass:[NSDictionary class]], @"%@: %@ answered %@", how, query, got);
          if (![got isKindOfClass:[NSDictionary class]]) continue;
          XCTAssertEqualObjects([got[@"value"] valueForKey:@"PlaceID"], queries[format], @"%@: %@", how, query);
          NSString *plan = [self planOf:[@"Places?" stringByAppendingString:query] by:service];
          BOOL measures = [query rangeOfString:@"$filter=geo.distance"].location != NSNotFound || [query rangeOfString:@"not (geo"].location != NSNotFound;
          XCTAssertEqual([plan rangeOfString:@"Apply filter"].location == NSNotFound, asks || !measures, @"%@: %@: %@", how, query, plan);
          // A page in that order (all are: the service's is 1000): the SQL
          // stores that shape such a fetch.
          BOOL ranks = asks && ![storeType isEqualToString:NSSQLiteStoreType];
          if (queries == ranked) XCTAssertEqual([plan rangeOfString:@"Apply orderby"].location == NSNotFound, ranks, @"%@: %@: %@", how, query, plan);
        }
      }
      // Pages by distance, each the next of them.
      service.maxPageSize = 2;
      NSMutableArray *paged = [NSMutableArray array];
      NSString *next = [NSString stringWithFormat:@"Places?$orderby=geo.distance(Location, %@)&$select=PlaceID&$count=true", seattle];
      for (NSUInteger page = 0; next && page < 5; page++) {
        id got = OISPairGET(service, next);
        XCTAssertTrue([got isKindOfClass:[NSDictionary class]], @"%@: %@ answered %@", how, next, got);
        if (![got isKindOfClass:[NSDictionary class]]) break;
        XCTAssertEqualObjects(got[@"@odata.count"], @5, @"%@", how);
        [paged addObjectsFromArray:[got[@"value"] valueForKey:@"PlaceID"]];
        next = [[got[@"@odata.nextLink"] stringByRemovingPercentEncoding] stringByReplacingOccurrencesOfString:@"http://example.test/odata/" withString:@""];
      }
      XCTAssertEqualObjects(paged, (@[ @4, @1, @3, @2, @5 ]), @"%@", how);
      // Written by a request, and taken away.
      NSDictionary *moved = @{ @"Location": @{ @"type": @"Point", @"coordinates": @[ @(-122.5), @47.5 ] } };
      XCTAssertEqual(OISPairSend(service, @"PATCH", @"Places(5)", moved), 204, @"%@", how);
      XCTAssertEqualObjects(OISPairGET(service, @"Places(5)")[@"Location"], moved[@"Location"], @"%@", how);
      XCTAssertEqual(OISPairSend(service, @"PATCH", @"Places(5)", @{ @"Location": [NSNull null] }), 204, @"%@", how);
      XCTAssertEqualObjects(OISPairGET(service, @"Places(5)")[@"Location"], [NSNull null], @"%@", how);
      id none = OISPairGET(service, @"Places?$filter=Location eq null&$orderby=PlaceID&$select=PlaceID");
      XCTAssertEqualObjects([none isKindOfClass:[NSDictionary class]] ? [none[@"value"] valueForKey:@"PlaceID"] : none, (@[ @4, @5 ]), @"%@", how);
    }
  }
}

- (void)testWhatTheClientWrites
{
  [self assertClientPredicates:@[
    @"unitPrice == 18", @"unitPrice != 18", @"unitPrice > 20", @"unitPrice >= 21.35", @"unitPrice < 10", @"unitPrice <= 10",
    @"discontinued == YES", @"discontinued == NO", @"name == nil", @"unitPrice == nil", @"unitPrice != nil", @"quantityPerUnit == nil",
    @"name == 'Chai'", @"name ==[c] 'chai'", @"name !=[c] 'chai'",
    @"name BEGINSWITH 'Chef'", @"name BEGINSWITH[c] 'chai'", @"name ENDSWITH 'Mix'", @"name CONTAINS 'Anton'", @"name CONTAINS[c] 'CHAI'",
    @"unitPrice > 10 AND discontinued == NO", @"unitPrice < 10 OR unitPrice > 30", @"NOT (unitPrice > 20)",
    @"NOT (name BEGINSWITH 'C') AND (unitPrice >= 10 OR discontinued == YES)",
    @"id IN {1, 3, 5}", @"name IN {'Chai', 'Ikura'}", @"unitPrice BETWEEN {10, 20}",
    @"category.name == 'Beverages'", @"category == nil", @"category != nil", @"category.id == 2",
    @"ANY suppliers.city == 'London'", @"ANY suppliers.country IN {'Japan', 'USA'}",
    @"SUBQUERY(suppliers, $s, $s.city == 'London' AND $s.country == 'UK').@count > 0",
    @"ALL suppliers.country == 'UK'", @"suppliers.@count == 0", @"suppliers.@count > 1",
    @"TRUEPREDICATE", @"FALSEPREDICATE",
  ] entity:@"Product" contexts:[self catalogs]];
}

- (void)testWhatTheServiceReads
{
  [self assertServiceFilters:@[
    @"UnitPrice eq 18", @"UnitPrice gt 20 and Discontinued eq false", @"not (UnitPrice gt 20)", @"UnitPrice eq null",
    @"ProductName eq 'Chai'", @"tolower(ProductName) eq 'chai'", @"toupper(ProductName) eq 'CHAI'",
    @"startswith(ProductName,'Chef')", @"endswith(ProductName,'Mix')", @"contains(ProductName,'Anton')",
    @"contains(tolower(ProductName),'chai')",
    @"ProductID in (1,3,5)", @"UnitPrice add 1 gt 20", @"UnitPrice mul 2 lt 30",
    @"Category/CategoryName eq 'Beverages'", @"Category eq null", @"Category ne null",
    @"Suppliers/any(s:s/City eq 'London')", @"Suppliers/all(s:s/Country eq 'UK')", @"Suppliers/any()",
    @"Suppliers/$count gt 1", @"Suppliers/any(s:s/City eq 'London' and s/Country eq 'UK')",
    @"true", @"false", @"Discontinued",
    // Read as ranges of their argument, written back as those ranges.
    @"floor(UnitPrice) eq 21", @"round(UnitPrice) gt 19", @"ceiling(UnitPrice) le 19",
  ] clientCannotWrite:@{
    @"matchesPattern(ProductName,'^Ch')": @"4.0: matchesPattern is 4.01's",
    @"not matchesPattern(QuantityPerUnit,'jars')": @"4.0: matchesPattern is 4.01's",
    // Read as MATCHES, which the client writes as matchesPattern.
    @"length(ProductName) gt 10": @"4.0: length() is read as a pattern, and 4.0 has no matchesPattern",
    @"length(QuantityPerUnit) le 16": @"4.0: as length(ProductName)",
  } entity:@"Product" contexts:[self catalogs]];
}

// A navigation's aggregate (Data Aggregation section 3.6.1): a key path's
// collection operator, products.@sum.unitPrice, in each store, which the
// client writes back as aggregate().
- (void)testAggregatesOfNavigations
{
  [self assertServiceFilters:@[
    @"Products/aggregate($count) gt 2",
    @"Products/aggregate(UnitPrice with sum) gt 40",
    @"Products/aggregate(UnitPrice with average) lt 20",
    @"Products/aggregate(UnitPrice with max) ge 30",
    @"Products/aggregate(UnitPrice with min) le 10",
    @"Products/aggregate(UnitPrice with max) gt Products/aggregate(UnitPrice with min)",
  ] clientCannotWrite:@{} entity:@"Category" contexts:[self catalogs]];
}

// substring, trim, indexof and concat compared with a literal: each read
// as a pattern the property matches (which the client writes back as
// matchesPattern, 4.01 only), or, for concat, as equality.
- (void)testStringFunctions
{
  NSString *pattern = @"4.0: read as a pattern, and 4.0 has no matchesPattern";
  NSString *whitespace = @"read as a pattern of \\s, which is Unicode's whitespace in ICU and ECMAScript's own in OData";
  [self assertServiceFilters:@[
    @"concat(ProductName,' tea') eq 'Chai tea'", @"concat('The ',ProductName) eq 'The Ikura'",
    @"concat(ProductName,' tea') ne 'Chai tea'", @"concat(ProductName,'x') eq 'x'",
  ] clientCannotWrite:@{
    @"substring(ProductName,1) eq 'hai'": pattern,
    @"substring(ProductName,0,4) eq 'Chef'": pattern,
    @"substring(ProductName,1,2) ne 'ha'": pattern,
    @"substring(ProductName,20) eq ''": pattern,
    @"trim(ProductName) eq 'Pavlova'": whitespace,
    @"trim(QuantityPerUnit) ne '48 - 6 oz jars'": whitespace,
    @"indexof(ProductName,'a') eq 2": pattern,
    @"indexof(ProductName,'Anton') ge 5": pattern,
    @"indexof(ProductName,'z') eq -1": pattern,
    @"indexof(QuantityPerUnit,'oz') lt 10": pattern,
    @"length(ProductName) eq 4": pattern,
    @"length(ProductName) ne 4": pattern,
  } entity:@"Product" contexts:[self catalogs]];
}

// matchesPattern is ECMAScript's (Part 2 section 5.1.1.5.4), read into
// MATCHES, which is ICU's: where the two read a pattern differently, the
// service reads it as ECMAScript does. Each pair is a pattern and the
// strings it is found in, among these.
- (void)testMatchesPatternIsECMAScripts
{
  NSArray *strings = @[ @"ab", @"a\nb", @"a\r\nb", @"b\na", @"x\u0663", @"x3", @"\r\nz", @"tab\tx" ];
  NSDictionary *found = @{
    @"^b": @[ @"b\na" ],                            // the start of the string, not of a line
    @"a$": @[ @"b\na" ],                            // the end, not before a line break
    @"a.b": @[],                                     // . is not a line terminator
    @"a[\\s\\S]b": @[ @"a\nb" ],
    @"a\\r\\nb": @[ @"a\r\nb" ],
    @"x\\d": @[ @"x3" ],                            // \d is ASCII
    @"\\w$": @[ @"ab", @"a\nb", @"a\r\nb", @"b\na", @"x3", @"\r\nz", @"tab\tx" ],
    @"^\\nz": @[],
    @"\\nz": @[ @"\r\nz" ],                        // found after the \r of a \r\n
    @"t.b": @[ @"tab\tx" ],
  };
  NSEntityDescription *product = OISCatalogModel().entitiesByName[@"Product"];
  for (NSString *pattern in found) {
    NSString *filter = [NSString stringWithFormat:@"matchesPattern(ProductName,'%@')", pattern];
    NSError *error = nil;
    NSPredicate *read = [self read:filter entity:product context:nil error:&error];
    XCTAssertNotNil(read, @"%@: %@", filter, error);
    NSMutableArray *got = [NSMutableArray array];
    for (NSString *string in strings) {
      if ([read evaluateWithObject:@{ @"name": string }]) [got addObject:string];
    }
    XCTAssertEqualObjects(got, found[pattern], @"%@ read as %@", filter, read);
  }
}

// $apply's groupby and aggregate, which the store does where it can do
// them exactly (SQLite on Apple; every store on GNUstep, FreeCoreData's SQL
// backends in SQL): the same groups, each with the same values, as the
// service makes in memory.
- (void)assertGroupings:(NSArray<NSString *> *)paths inStore:(NSArray<NSString *> *)storePaths
               contexts:(NSArray<NSManagedObjectContext *> *)contexts entitySet:(NSString *)set entity:(NSString *)entityName
{
  NSMutableDictionary *expected = [NSMutableDictionary dictionary];
  for (NSManagedObjectContext *context in contexts) {
    NSPersistentStoreCoordinator *coordinator = context.persistentStoreCoordinator;
    NSString *store = ((NSPersistentStore *)coordinator.persistentStores.firstObject).type;
    ODataService *service = [[ODataService alloc] initWithPersistentStoreCoordinator:coordinator
                                                                         serviceRoot:[NSURL URLWithString:@"http://example.test/odata/"]];
    OISPairGroupingHandler *handler = [[OISPairGroupingHandler alloc] initWithEntity:coordinator.managedObjectModel.entitiesByName[entityName]];
    [service setHandler:handler forEntitySet:set];
#if defined(__APPLE__)
    BOOL groups = [store isEqualToString:NSSQLiteStoreType];
#else
    BOOL groups = YES;
#endif
    for (NSString *path in paths) {
      NSUInteger before = handler.groupings;
      id got = OISPairGET(service, path);
      XCTAssertTrue([got isKindOfClass:[NSDictionary class]], @"%@: %@ answered %@", store, path, got);
      if (![got isKindOfClass:[NSDictionary class]]) continue;
      NSSet *rows = [NSSet setWithArray:got[@"value"]];
      if (expected[path]) XCTAssertEqualObjects(rows, expected[path], @"%@: %@", store, path);
      else expected[path] = rows;
      BOOL inStore = groups && [storePaths containsObject:path];
      XCTAssertEqual(handler.groupings - before, (NSUInteger)(inStore ? 1 : 0), @"%@: %@ grouped %@", store, path, inStore ? @"here" : @"by the store");
    }
  }
}

- (void)testGroupingInTheStore
{
  NSArray *inStore = @[
    @"Products?$apply=groupby((Category/CategoryName),aggregate($count as N))",
    @"Products?$apply=groupby((Category/CategoryName,Discontinued),aggregate(ProductID with sum as S,ProductID with average as A,ProductID with min as Lo,ProductID with max as Hi,$count as N))",
    @"Products?$apply=aggregate(ProductID with sum as S,ProductID with average as A,$count as N)",
    @"Products?$apply=filter(ProductID gt 100)/aggregate(ProductID with sum as S,ProductID with average as A,ProductID with min as Lo,$count as N)",
    @"Products?$apply=filter(UnitPrice gt 15)/groupby((Discontinued))",
    @"Products?$apply=groupby((Category/CategoryName),aggregate(ProductID with sum as S))/filter(S gt 5)&$orderby=S desc&$count=true",
    @"Products?$apply=groupby((Category/CategoryID),aggregate(ProductID with average as A))/compute(A mul 2 as B)/groupby((B),aggregate($count as N))",
  ];
  NSArray *inMemory = @[
    @"Products?$apply=groupby((Category/CategoryName),aggregate(UnitPrice with sum as T))",
    @"Products?$apply=groupby((Category/CategoryName),aggregate(ProductID with countdistinct as D))",
    @"Products?$apply=groupby((Category/CategoryName),aggregate(ProductName with max as Last))",
    @"Products?$apply=compute(ProductID mul 2 as Twice)/aggregate(Twice with sum as S)",
  ];
  [self assertGroupings:[inStore arrayByAddingObjectsFromArray:inMemory] inStore:inStore contexts:[self catalogs] entitySet:@"Products" entity:@"Product"];
  NSArray *staff = @[
    @"Employees?$apply=aggregate(Hired with min as First,Hired with max as Last,$count as N)",
    @"Employees?$apply=groupby((Manager/Name),aggregate(Id with sum as S,Hired with max as Last))",
  ];
  [self assertGroupings:staff inStore:staff contexts:[self staffs] entitySet:@"Employees" entity:@"Employee"];
}

static id OISWithoutETags(id json)
{
  if ([json isKindOfClass:[NSArray class]]) {
    NSMutableArray *out = [NSMutableArray array];
    for (id item in json) [out addObject:OISWithoutETags(item)];
    return out;
  }
  if (![json isKindOfClass:[NSDictionary class]]) return json;
  NSMutableDictionary *out = [NSMutableDictionary dictionary];
  for (NSString *key in json) if (![key isEqualToString:@"@odata.etag"]) out[key] = OISWithoutETags(json[key]);
  return out;
}

// $expand of a to-many relationship, fetched for all the parents on a
// page at once, with its filter and ordering in the store: the same
// members, in the same order, as over the in-memory store.
- (void)assertExpansions:(NSArray<NSString *> *)paths contexts:(NSArray<NSManagedObjectContext *> *)contexts
{
  NSMutableDictionary *expected = [NSMutableDictionary dictionary];
  for (NSManagedObjectContext *context in contexts) {
    NSPersistentStoreCoordinator *coordinator = context.persistentStoreCoordinator;
    NSString *store = ((NSPersistentStore *)coordinator.persistentStores.firstObject).type;
    ODataService *service = [[ODataService alloc] initWithPersistentStoreCoordinator:coordinator
                                                                         serviceRoot:[NSURL URLWithString:@"http://example.test/odata/"]];
    for (NSString *path in paths) {
      id got = OISPairGET(service, path);
      XCTAssertTrue([got isKindOfClass:[NSDictionary class]], @"%@: %@ answered %@", store, path, got);
      if (![got isKindOfClass:[NSDictionary class]]) continue;
      // ETags are the store's own; the rest is the same everywhere.
      id value = OISWithoutETags(got[@"value"]);
      if (expected[path]) XCTAssertEqualObjects(value, expected[path], @"%@: %@", store, path);
      else expected[path] = value;
    }
  }
}

- (void)testExpansionsInTheStore
{
  [self assertExpansions:@[
    @"Categories?$expand=Products($select=ProductName)&$orderby=CategoryID",
    @"Categories?$expand=Products($filter=UnitPrice gt 15;$orderby=UnitPrice desc;$select=ProductName,UnitPrice)&$orderby=CategoryID",
    @"Categories?$expand=Products($filter=startswith(ProductName,'Ch');$top=1;$skip=1;$count=true;$select=ProductName)&$orderby=CategoryID",
    @"Categories?$expand=Products($search=chef;$select=ProductName)&$orderby=CategoryID",
    @"Categories?$expand=Products/$count&$orderby=CategoryID",
    @"Categories?$expand=Products($filter=length(ProductName) gt 5;$select=ProductName;$expand=Suppliers($select=CompanyName;$orderby=CompanyName))&$orderby=CategoryID",
    @"Categories?$filter=CategoryID eq 2&$expand=Products($orderby=ProductName desc;$select=ProductName)",
    @"Suppliers?$expand=Products($select=ProductName;$orderby=ProductID)&$orderby=SupplierID",
  ] contexts:[self catalogs]];
  [self assertExpansions:@[
    @"Employees?$expand=Reports($select=Name;$orderby=Name desc)&$orderby=Id",
    @"Employees?$expand=Reports($levels=max;$select=Name)&$orderby=Id",
    @"Employees?$filter=Id eq 1&$expand=Reports($filter=Name ne 'Cy';$expand=Reports($select=Name);$select=Name)",
  ] contexts:[self staffs]];
}

// $filter's logic is three-valued (URL conventions 5.1.1.1.7-9): a
// function of a null is null (5.1.1.4), as are a null Boolean, has of a
// null, and any or all over a null collection (5.1.1.15); not null is null,
// and null is left out. A comparison is never null: null eq a value is
// false, null ne a value true, null gt a value false (5.1.1.1.1-6), so its
// not keeps the row. Each with the rows the spec gives, in every store,
// and written back by the client to the same rows.
- (void)assertFilter:(NSString *)filter entity:(NSString *)entityName selects:(NSArray *)ids contexts:(NSArray *)contexts
{
  for (NSManagedObjectContext *context in contexts) {
    NSEntityDescription *entity = context.persistentStoreCoordinator.managedObjectModel.entitiesByName[entityName];
    NSString *store = ((NSPersistentStore *)context.persistentStoreCoordinator.persistentStores.firstObject).type;
    NSError *error = nil;
    NSPredicate *read = [self read:filter entity:entity context:context error:&error];
    XCTAssertEqualObjects([self idsOf:entityName where:read in:context], ids, @"%@: %@ read as %@ (%@)", store, filter, read, error);
  }
}

- (void)testNotIsThreeValued
{
  // Products: QuantityPerUnit null for 3, 5, 7, 8; Discontinued null for 7,
  // true for 5 and 8; UnitPrice null for 8. "jars" in 4 and 6's.
  NSArray *catalogs = [self catalogs];
  NSDictionary<NSString *, NSArray *> *products = @{
    @"not contains(QuantityPerUnit,'jars')": @[ @1, @2, @9 ],
    @"not Discontinued": @[ @1, @2, @3, @4, @6, @9 ],
    @"not (contains(QuantityPerUnit,'jars') or Discontinued)": @[ @1, @2, @9 ],
    @"not (contains(QuantityPerUnit,'jars') and UnitPrice gt 20)": @[ @1, @2, @3, @7, @8, @9 ],
    @"not not contains(QuantityPerUnit,'jars')": @[ @4, @6 ],
    @"contains(QuantityPerUnit,'jars') or not contains(QuantityPerUnit,'jars')": @[ @1, @2, @4, @6, @9 ],
    @"not startswith(QuantityPerUnit,'1') and not endswith(QuantityPerUnit,'jars')": @[ @2, @9 ],
    // Comparisons are two-valued: their not keeps the null rows.
    @"not (UnitPrice gt 20)": @[ @1, @2, @3, @7, @8, @9 ],
    @"not (QuantityPerUnit eq '48 - 6 oz jars')": @[ @1, @2, @3, @5, @6, @7, @8, @9 ],
    @"QuantityPerUnit ne '48 - 6 oz jars'": @[ @1, @2, @3, @5, @6, @7, @8, @9 ],
    @"not (Discontinued eq true)": @[ @1, @2, @3, @4, @6, @7, @9 ],
  };
  for (NSString *filter in products) [self assertFilter:filter entity:@"Product" selects:products[filter] contexts:catalogs];
  // Categories: Beverages' products 1, 2, 7 (7's QuantityPerUnit null),
  // Condiments' 3, 4, 5, 9 (3 and 5's null), Produce none.
  NSDictionary<NSString *, NSArray *> *categories = @{
    @"not Products/any(p:contains(p/QuantityPerUnit,'ml'))": @[ @3 ],
    @"Products/any(p:not contains(p/QuantityPerUnit,'ml'))": @[ @1, @2 ],
    @"not Products/all(p:contains(p/QuantityPerUnit,'jars'))": @[ @1, @2 ],
    @"Products/all(p:not contains(p/QuantityPerUnit,'ml'))": @[ @3 ],
  };
  for (NSString *filter in categories) [self assertFilter:filter entity:@"Category" selects:categories[filter] contexts:catalogs];
  // Staff: Ann (1) has no manager, so Manager/Reports is null for her; Cy
  // and Di are no Managers, so the cast is null for them.
  NSArray *staffs = [self staffs];
  NSDictionary<NSString *, NSArray *> *employees = @{
    @"not Manager/Reports/any()": @[],
    @"not Manager/Reports/any(r:r/Name eq 'Cy')": @[ @2 ],
    @"not Manager/Reports/all(r:r/Name eq 'Cy')": @[ @2, @3, @4 ],
    @"not (Default.Manager/Budget gt 1000)": @[ @2, @3, @4 ],
    @"not (Default.Manager/Budget eq 800)": @[ @1, @3, @4 ],
  };
  for (NSString *filter in employees) [self assertFilter:filter entity:@"Employee" selects:employees[filter] contexts:staffs];

  // And each written back by the client, to the same rows.
  [self assertServiceFilters:products.allKeys clientCannotWrite:@{} entity:@"Product" contexts:catalogs];
  [self assertServiceFilters:categories.allKeys clientCannotWrite:@{} entity:@"Category" contexts:catalogs];
  [self assertServiceFilters:employees.allKeys clientCannotWrite:@{} entity:@"Employee" contexts:staffs];

  // Core Data's NOT is two-valued: NOT of a function of nil is true. The
  // client writes it so that the service, three-valued, selects the same.
  [self assertClientPredicates:@[
    @"NOT (quantityPerUnit CONTAINS 'jars')", @"NOT (quantityPerUnit BEGINSWITH '1' OR discontinued == YES)",
    @"NOT (quantityPerUnit ENDSWITH 'jars' AND unitPrice > 20)", @"NOT NOT (quantityPerUnit CONTAINS 'oz')",
    @"NOT (quantityPerUnit CONTAINS[c] 'JARS')",
    @"NOT (SUBQUERY(suppliers, $s, NOT ($s.city CONTAINS 'o')).@count > 0)",
  ] entity:@"Product" contexts:catalogs];
  // Through a nil to-one the stores differ (Apple's count nil, FreeCoreData
  // 0, and ANY raises on one of them), so the members' nulls are what is
  // asked here; the to-one's are in the service's filters above.
  [self assertClientPredicates:@[
    @"NOT (ANY products.quantityPerUnit CONTAINS 'ml')",
    @"SUBQUERY(products, $p, $p.quantityPerUnit CONTAINS 'ml').@count == 0",
    @"SUBQUERY(products, $p, NOT ($p.quantityPerUnit CONTAINS 'jars')).@count == 0",
    @"NOT (SUBQUERY(products, $p, $p.quantityPerUnit ENDSWITH 'jars').@count > 0)",
  ] entity:@"Category" contexts:catalogs];
}

- (void)testTypesAndDates
{
  [self assertServiceFilters:@[
    @"Name eq 'Ann'",
    @"Manager/Name eq 'Ann'",
    @"Reports/any(r:r/Name eq 'Cy')",
    // Through a to-one that may be null (Ann has no manager): null there.
    @"Manager/Reports/any()", @"Manager/Reports/any(r:r/Name eq 'Cy')", @"not Manager/Reports/any()",
    @"Manager/Reports/$count gt 1", @"Manager/Reports/$count eq 0", @"Manager/Reports/all(r:r/Name eq 'Cy')",
    @"isof(Default.Manager)", @"not isof(Default.Manager)", @"isof(Manager,Default.Manager)",
    @"Default.Manager/Budget gt 1000", @"Default.Manager/Budget eq null", @"Manager/Default.Manager/Budget lt 1000",
    @"Reports/any(r:isof(r,Default.Manager))", @"Reports/Default.Manager/any(m:m/Budget lt 1000)",
    @"year(Hired) eq 2025", @"year(Hired) ne 2025", @"date(Hired) eq 2024-12-31",
    @"year(Hired) in (2019,2025)", @"year(Hired) lt 2024",
    // A range in each year (month) or month (day) the dates span.
    // (hour() over these six years would be more ranges than a store takes.)
    @"month(Hired) eq 12", @"month(Hired) ne 6", @"month(Hired) ge 6", @"day(Hired) eq 1",
  ] clientCannotWrite:@{} entity:@"Employee" contexts:[self staffs]];
  for (NSManagedObjectContext *context in [self staffs]) {
    NSEntityDescription *entity = context.persistentStoreCoordinator.managedObjectModel.entitiesByName[@"Employee"];
    NSError *error = nil;
    NSPredicate *read = [self read:@"Manager/Reports/any()" entity:entity context:context error:&error];
    XCTAssertEqualObjects([self idsOf:@"Employee" where:read in:context], (@[ @2, @3, @4 ]), @"%@", read);
    // Ann's Manager/Reports is null (5.1.1.15): no comparison of it, nor
    // all, holds, so she is left out.
    read = [self read:@"Manager/Reports/all(r:r/Name eq 'Cy')" entity:entity context:context error:&error];
    XCTAssertEqualObjects([self idsOf:@"Employee" where:read in:context], @[], @"%@", read);
    read = [self read:@"Manager/Reports/$count eq 0" entity:entity context:context error:&error];
    XCTAssertEqualObjects([self idsOf:@"Employee" where:read in:context], @[], @"%@", read);
    read = [self read:@"Manager/Reports/$count gt 1" entity:entity context:context error:&error];
    XCTAssertEqualObjects([self idsOf:@"Employee" where:read in:context], (@[ @3, @4 ]), @"%@", read);
    // not null is null (5.1.1.1.9): she is left out of its not too.
    read = [self read:@"not Manager/Reports/any()" entity:entity context:context error:&error];
    XCTAssertEqualObjects([self idsOf:@"Employee" where:read in:context], @[], @"%@", read);
  }
  NSDictionary *entities = OISStaffModel().entitiesByName;
  NSEntityDescription *employee = entities[@"Employee"], *manager = entities[@"Manager"];
  [self assertClientPredicates:@[
    [NSPredicate predicateWithFormat:@"entity == %@", manager],
    [NSPredicate predicateWithFormat:@"entity == %@", employee],
    [NSPredicate predicateWithFormat:@"entity != %@", employee],
    [NSPredicate predicateWithFormat:@"entity IN %@", @[ employee, manager ]],
    [NSPredicate predicateWithFormat:@"manager.entity == %@", manager],
    [NSPredicate predicateWithFormat:@"entity == %@ AND budget > 1000", manager],
    [NSPredicate predicateWithFormat:@"SUBQUERY(reports, $r, $r.entity == %@).@count > 0", manager],
  ] entity:@"Employee" contexts:[self staffs]];
}

// An attribute's collection of values (a Transformable holding an array),
// in every store: written and read through the service as an array, and
// asked with any, all and $count. A store that keeps the elements where it
// can ask them, and says it does, answers; over any other the service gives
// the same answer, over the rows the rest of the filter allows.
- (void)testCollectionsOfValuesInEveryStore
{
  NSNull *none = [NSNull null];
  NSArray *rows = @[
    @{ @"NoteID": @1, @"Title": @"one", @"Tags": @[ @"a", @"b" ], @"Scores": @[ @1, @2, @3 ], @"Ratios": @[ @0.5 ], @"Flags": @[ @YES ],
       @"Dates": @[ @"2024-01-01T00:00:00Z" ] },
    @{ @"NoteID": @2, @"Title": @"two", @"Tags": @[ @"b" ], @"Scores": @[ @10 ], @"Ratios": @[ @1.5, @2.5 ], @"Flags": @[ @NO, @NO ],
       @"Dates": @[ @"2025-06-01T12:00:00Z", @"2026-01-01T00:00:00Z" ] },
    @{ @"NoteID": @3, @"Title": @"three", @"Tags": @[], @"Scores": @[], @"Ratios": @[], @"Flags": @[], @"Dates": @[] },
    @{ @"NoteID": @4, @"Title": @"four" },
    @{ @"NoteID": @5, @"Title": @"five", @"Tags": @[ @"c", @"a" ], @"Scores": @[ @3, @30 ] },
    @{ @"NoteID": @6, @"Title": @"six", @"Tags": @[ none, @"abc" ], @"Scores": @[ none ], @"Ratios": @[ none, @9.5 ], @"Flags": @[ @YES, none ],
       @"Dates": @[ none, @"2020-01-01T00:00:00Z" ] },
  ];
  NSDictionary *expected = @{
    @"Tags/any(t:t eq 'a')": @[ @1, @5 ],
    @"not Tags/any(t:t eq 'a')": @[ @2, @3, @4, @6 ],
    @"Tags/any(t:t eq 'b') and Title ne 'two'": @[ @1 ],
    @"Tags/any(t:t eq 'b') or Title eq 'four'": @[ @1, @2, @4 ],
    @"Tags/any()": @[ @1, @2, @5, @6 ],
    @"not Tags/any()": @[ @3, @4 ],
    @"Tags/all(t:t ne 'b')": @[ @3, @4, @5, @6 ],
    @"Tags/any(t:t ne 'b')": @[ @1, @5, @6 ],
    @"Tags/all(t:t eq 'b')": @[ @2, @3, @4 ],
    @"not Tags/all(t:t eq 'b')": @[ @1, @5, @6 ],
    @"Tags/any(t:startswith(t,'ab'))": @[ @6 ],
    @"Tags/any(t:tolower(t) eq 'a')": @[ @1, @5 ],
    @"Tags/any(t:t in ('c','abc'))": @[ @5, @6 ],
    @"Tags/all(t:t in ('a','b'))": @[ @1, @2, @3, @4 ],
    @"Tags/any(t:t eq null)": @[ @6 ],
    @"Tags/all(t:t ne null)": @[ @1, @2, @3, @4, @5 ],
    @"Tags/$count eq 2": @[ @1, @5, @6 ],
    @"Tags/$count lt 2": @[ @2, @3, @4 ],
    @"not (Tags/$count ge 1)": @[ @3, @4 ],
    @"Tags/$count($filter=$this eq 'a' or $this eq 'b') eq 2": @[ @1 ],
    @"Scores/any(s:s gt 5)": @[ @2, @5 ],
    @"Scores/all(s:s lt 5)": @[ @1, @3, @4 ],
    @"Scores/all(s:s ge 1 and s le 10)": @[ @1, @2, @3, @4 ],
    @"Scores/any(s:not (s ge 5))": @[ @1, @5, @6 ],
    @"Ratios/any(r:r ge 2.5)": @[ @2, @6 ],
    @"Ratios/all(r:r lt 5)": @[ @1, @2, @3, @4, @5 ],
    @"Flags/any(f:f eq true)": @[ @1, @6 ],
    @"Flags/any(f:f eq false)": @[ @2 ],
    @"Flags/all(f:f eq true)": @[ @1, @3, @4, @5 ],
    @"Dates/any(d:d gt 2025-01-01T00:00:00Z)": @[ @2 ],
    @"Dates/all(d:d gt 2023-01-01T00:00:00Z)": @[ @1, @2, @3, @4, @5 ],
  };
  for (NSNumber *marked in @[ @NO, @YES ]) {
    for (NSString *storeType in [self storeTypes]) {
      NSManagedObjectContext *context = [self contextForModel:OISPairNotesModel(marked.boolValue) storeType:storeType];
      NSString *how = [NSString stringWithFormat:@"%@%@", storeType, marked.boolValue ? @", marked" : @""];
      BOOL asks = marked.boolValue && OISPairAsksInside(context);
      ODataService *service = [[ODataService alloc] initWithPersistentStoreCoordinator:context.persistentStoreCoordinator
                                                                           serviceRoot:[NSURL URLWithString:@"http://example.test/odata/"]];
      for (NSDictionary *row in rows) XCTAssertEqual(OISPairSend(service, @"POST", @"Notes", row), 201, @"%@: %@", how, row);
      for (NSString *filter in expected) {
        NSString *query = [NSString stringWithFormat:@"Notes?$filter=%@&$orderby=NoteID&$select=NoteID", filter];
        id got = OISPairGET(service, query);
        XCTAssertTrue([got isKindOfClass:[NSDictionary class]], @"%@: %@ answered %@", how, filter, got);
        if (![got isKindOfClass:[NSDictionary class]]) continue;
        XCTAssertEqualObjects([got[@"value"] valueForKey:@"NoteID"], expected[filter], @"%@: %@", how, filter);
        NSString *plan = [self planOf:query by:service];
        XCTAssertEqual([plan rangeOfString:@"Apply filter"].location == NSNotFound, asks, @"%@: %@: %@", how, filter, plan);
      }
      // As they were written, from the store (not this context's objects).
      id two = OISPairGET(service, @"Notes(2)");
      XCTAssertTrue([two isKindOfClass:[NSDictionary class]], @"%@: %@", how, two);
      if (![two isKindOfClass:[NSDictionary class]]) continue;
      for (NSString *name in @[ @"Tags", @"Scores", @"Ratios", @"Flags", @"Dates" ]) {
        XCTAssertEqualObjects(two[name], rows[1][name], @"%@: %@", how, name);
      }
      XCTAssertEqual(OISPairSend(service, @"PATCH", @"Notes(2)", (@{ @"Tags": @[ @"b", @"z" ], @"Scores": @[] })), 204, @"%@", how);
      XCTAssertEqual(OISPairSend(service, @"PATCH", @"Notes(2)", (@{ @"Scores": @[ @"many" ] })), 400, @"%@", how);
      id counted = OISPairGET(service, @"Notes?$filter=Tags/any(t:t eq 'z') or Scores/$count eq 0&$count=true&$top=1&$orderby=NoteID desc&$select=NoteID");
      XCTAssertTrue([counted isKindOfClass:[NSDictionary class]], @"%@: %@", how, counted);
      if (![counted isKindOfClass:[NSDictionary class]]) continue;
      XCTAssertEqualObjects(counted[@"@odata.count"], @3, @"%@", how);
      XCTAssertEqualObjects([counted[@"value"] valueForKey:@"NoteID"], (@[ @4 ]), @"%@", how);

      // What the store answers is bounded by no rows in memory, is asked in
      // a path too, and is read a page at a time by its key.
      service.maxRowsInMemory = 2;
      id few = OISPairGET(service, @"Notes?$filter=Tags/any(t:t eq 'a')&$orderby=NoteID&$select=NoteID");
      id path = OISPairGET(service, @"Notes/$filter(Tags/any(t:t eq 'a'))?$orderby=NoteID&$select=NoteID");
      XCTAssertEqual([few isKindOfClass:[NSDictionary class]], asks, @"%@: %@", how, few);
      XCTAssertEqual([path isKindOfClass:[NSDictionary class]], asks, @"%@: %@", how, path);
      if (!asks) continue;
      XCTAssertEqualObjects([few[@"value"] valueForKey:@"NoteID"], (@[ @1, @5 ]), @"%@", how);
      XCTAssertEqualObjects([path[@"value"] valueForKey:@"NoteID"], (@[ @1, @5 ]), @"%@", how);
      service.maxPageSize = 1;
      id first = OISPairGET(service, @"Notes?$filter=Tags/any(t:t eq 'a')&$select=NoteID");
      XCTAssertTrue([first[@"@odata.nextLink"] rangeOfString:@"skiptoken=k"].location != NSNotFound, @"%@: %@", how, first);
      NSString *next = [[first[@"@odata.nextLink"] stringByRemovingPercentEncoding] stringByReplacingOccurrencesOfString:@"http://example.test/odata/" withString:@""];
      id second = OISPairGET(service, next);
      XCTAssertEqualObjects([second isKindOfClass:[NSDictionary class]] ? [second[@"value"] valueForKey:@"NoteID"] : second, (@[ @5 ]), @"%@", how);
    }
  }
}

@end
