// ODataKit — a point on the Earth: Edm.GeographyPoint.
// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later

#import "ODataGeographyPoint.h"
#include <math.h>

NSString * const ODataGeographyPointTransformerName = @"ODataGeographyPointTransformer";

// The Earth's mean radius in metres (IUGG): the sphere geo.distance is
// measured on.
static const double OISEarthRadius = 6371008.8;

static BOOL OISIsNumber(id value)
{
  return [value isKindOfClass:[NSNumber class]] && ![value isKindOfClass:[@YES class]] && isfinite([value doubleValue]);
}

// A number as JSON and a URL write it: no exponent, no more digits than
// tell it from its neighbours.
static NSString *OISCoordinateText(double value)
{
  if (value == 0) return @"0";  // not -0
  for (int digits = 1; digits <= 17; digits++) {
    NSString *text = [NSString stringWithFormat:@"%.*g", digits, value];
    if (strtod(text.UTF8String, NULL) != value) continue;
    if ([text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"eE"]].location == NSNotFound) return text;
    break;
  }
  NSString *fixed = [NSString stringWithFormat:@"%.15f", value];
  while ([fixed hasSuffix:@"0"]) fixed = [fixed substringToIndex:fixed.length - 1];
  return [fixed hasSuffix:@"."] ? [fixed substringToIndex:fixed.length - 1] : fixed;
}

@implementation ODataGeographyPoint

+ (instancetype)pointWithLatitude:(double)latitude longitude:(double)longitude
{
  return [[self alloc] initWithLatitude:latitude longitude:longitude altitude:nil];
}

+ (instancetype)pointWithLatitude:(double)latitude longitude:(double)longitude altitude:(NSNumber *)altitude
{
  return [[self alloc] initWithLatitude:latitude longitude:longitude altitude:altitude];
}

- (instancetype)initWithLatitude:(double)latitude longitude:(double)longitude altitude:(NSNumber *)altitude
{
  if ((self = [super init])) {
    _latitude = latitude;
    _longitude = longitude;
    _altitude = altitude ? @(altitude.doubleValue) : nil;
  }
  return self;
}

// Whether coordinates are a place: finite, and in their ranges.
+ (BOOL)hasLatitude:(double)latitude longitude:(double)longitude
{
  return isfinite(latitude) && isfinite(longitude) && latitude >= -90 && latitude <= 90 && longitude >= -180 && longitude <= 180;
}

#pragma mark A value

- (id)copyWithZone:(NSZone *)zone
{
  return self;
}

- (BOOL)isEqual:(id)other
{
  if (other == self) return YES;
  if (![other isKindOfClass:[ODataGeographyPoint class]]) return NO;
  ODataGeographyPoint *point = other;
  if (_latitude != point.latitude || _longitude != point.longitude) return NO;
  return _altitude == point.altitude || (_altitude && point.altitude && _altitude.doubleValue == point.altitude.doubleValue);
}

- (NSUInteger)hash
{
  return @(_latitude).hash * 31 + @(_longitude).hash;
}

- (NSString *)description
{
  return [self wellKnownText];
}

#pragma mark Archiving

+ (BOOL)supportsSecureCoding
{
  return YES;
}

- (void)encodeWithCoder:(NSCoder *)coder
{
  [coder encodeDouble:_latitude forKey:@"latitude"];
  [coder encodeDouble:_longitude forKey:@"longitude"];
  if (_altitude) [coder encodeObject:_altitude forKey:@"altitude"];
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
  NSNumber *altitude = [coder containsValueForKey:@"altitude"] ? [coder decodeObjectOfClass:[NSNumber class] forKey:@"altitude"] : nil;
  return [self initWithLatitude:[coder decodeDoubleForKey:@"latitude"] longitude:[coder decodeDoubleForKey:@"longitude"] altitude:altitude];
}

#pragma mark Distance

// The haversine formula: steady for points close together, where the
// spherical law of cosines loses its digits.
- (double)distanceToPoint:(ODataGeographyPoint *)other
{
  double radians = M_PI / 180;
  double lat1 = _latitude * radians, lat2 = other.latitude * radians;
  double dLat = lat2 - lat1, dLon = (other.longitude - _longitude) * radians;
  double a = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2);
  if (a > 1) a = 1;
  return 2 * OISEarthRadius * asin(sqrt(a));
}

#pragma mark GeoJSON

+ (instancetype)pointWithJSON:(id)json
{
  if (![json isKindOfClass:[NSDictionary class]] || ![json[@"type"] isEqual:@"Point"]) return nil;
  id crs = json[@"crs"];
  if (crs && crs != [NSNull null]) {
    // A named reference system, and only the one a geography point is in.
    id name = [crs isKindOfClass:[NSDictionary class]] && [crs[@"properties"] isKindOfClass:[NSDictionary class]] ? crs[@"properties"][@"name"] : nil;
    if (![name isKindOfClass:[NSString class]] || ![[name uppercaseString] hasSuffix:@"EPSG:4326"]) return nil;
  }
  NSArray *coordinates = json[@"coordinates"];
  if (![coordinates isKindOfClass:[NSArray class]] || coordinates.count < 2 || coordinates.count > 3) return nil;
  for (id coordinate in coordinates) {
    if (!OISIsNumber(coordinate)) return nil;
  }
  double longitude = [coordinates[0] doubleValue], latitude = [coordinates[1] doubleValue];
  if (![self hasLatitude:latitude longitude:longitude]) return nil;
  return [[self alloc] initWithLatitude:latitude longitude:longitude altitude:coordinates.count == 3 ? coordinates[2] : nil];
}

- (NSDictionary *)JSONValue
{
  NSMutableArray *coordinates = [NSMutableArray arrayWithObjects:@(_longitude), @(_latitude), nil];
  if (_altitude) [coordinates addObject:_altitude];
  return @{ @"type": @"Point", @"coordinates": coordinates };
}

#pragma mark Coordinates, as a composite attribute keeps them

// The composite attribute's elements by name: none for another attribute.
// By number and by key, as neither is in every Core Data this builds on.
static NSDictionary<NSString *, NSAttributeDescription *> *OISElementsOf(NSAttributeDescription *attribute)
{
  static const NSUInteger composite = 2100;  // NSCompositeAttributeType
  if (![attribute isKindOfClass:[NSAttributeDescription class]] || (NSUInteger)attribute.attributeType != composite) return nil;
  if (![attribute respondsToSelector:NSSelectorFromString(@"elements")]) return nil;
  NSMutableDictionary *elements = [NSMutableDictionary dictionary];
  for (NSAttributeDescription *element in [attribute valueForKey:@"elements"]) elements[element.name] = element;
  return elements;
}

static BOOL OISIsReal(NSAttributeDescription *attribute)
{
  return attribute.attributeType == NSDoubleAttributeType || attribute.attributeType == NSFloatAttributeType;
}

+ (BOOL)isKeptInCompositeAttribute:(NSAttributeDescription *)attribute
{
  NSDictionary *elements = OISElementsOf(attribute);
  return OISIsReal(elements[@"latitude"]) && OISIsReal(elements[@"longitude"]);
}

+ (BOOL)altitudeIsKeptInCompositeAttribute:(NSAttributeDescription *)attribute
{
  return OISElementsOf(attribute)[@"altitude"] != nil;
}

+ (instancetype)pointWithCoordinates:(NSDictionary *)coordinates
{
  if (![coordinates isKindOfClass:[NSDictionary class]]) return nil;
  id latitude = coordinates[@"latitude"], longitude = coordinates[@"longitude"], altitude = coordinates[@"altitude"];
  if (!OISIsNumber(latitude) || !OISIsNumber(longitude)) return nil;
  if (![self hasLatitude:[latitude doubleValue] longitude:[longitude doubleValue]]) return nil;
  return [[self alloc] initWithLatitude:[latitude doubleValue] longitude:[longitude doubleValue] altitude:OISIsNumber(altitude) ? altitude : nil];
}

- (NSDictionary *)coordinates
{
  NSMutableDictionary *coordinates = [NSMutableDictionary dictionaryWithDictionary:@{ @"latitude": @(_latitude), @"longitude": @(_longitude) }];
  if (_altitude) coordinates[@"altitude"] = _altitude;
  return coordinates;
}

#pragma mark Well-known text

+ (instancetype)pointWithWellKnownText:(NSString *)text
{
  NSScanner *scanner = [NSScanner scannerWithString:text];
  scanner.caseSensitive = NO;
  scanner.charactersToBeSkipped = [NSCharacterSet whitespaceAndNewlineCharacterSet];
  if ([scanner scanString:@"SRID" intoString:NULL]) {
    NSInteger srid = 0;
    if (![scanner scanString:@"=" intoString:NULL] || ![scanner scanInteger:&srid] || srid != 4326 || ![scanner scanString:@";" intoString:NULL]) return nil;
  }
  if (![scanner scanString:@"POINT" intoString:NULL]) return nil;
  [scanner scanString:@"Z" intoString:NULL];
  if (![scanner scanString:@"(" intoString:NULL]) return nil;
  double longitude = 0, latitude = 0, altitude = 0;
  if (![scanner scanDouble:&longitude] || ![scanner scanDouble:&latitude]) return nil;
  BOOL high = [scanner scanDouble:&altitude];
  if (![scanner scanString:@")" intoString:NULL] || !scanner.isAtEnd) return nil;
  if (![self hasLatitude:latitude longitude:longitude] || (high && !isfinite(altitude))) return nil;
  return [[self alloc] initWithLatitude:latitude longitude:longitude altitude:high ? @(altitude) : nil];
}

- (NSString *)wellKnownText
{
  NSMutableString *text = [NSMutableString stringWithFormat:@"SRID=4326;POINT(%@ %@", OISCoordinateText(_longitude), OISCoordinateText(_latitude)];
  if (_altitude) [text appendFormat:@" %@", OISCoordinateText(_altitude.doubleValue)];
  [text appendString:@")"];
  return text;
}

- (NSString *)URLLiteral
{
  return [NSString stringWithFormat:@"geography'%@'", [self wellKnownText]];
}

@end

@implementation ODataGeographyPointTransformer

// Under its name before any model asks for it: a class of the name is
// found by Apple's +valueTransformerForName:, but not by every Foundation.
+ (void)load
{
  @autoreleasepool {
    [NSValueTransformer setValueTransformer:[[self alloc] init] forName:ODataGeographyPointTransformerName];
  }
}

+ (Class)transformedValueClass
{
  return [NSData class];
}

+ (BOOL)allowsReverseTransformation
{
  return YES;
}

// A point, or an array of them (a Collection(Edm.GeographyPoint)).
- (id)transformedValue:(id)value
{
  if (!value) return nil;
  return [NSKeyedArchiver archivedDataWithRootObject:value requiringSecureCoding:YES error:NULL];
}

- (id)reverseTransformedValue:(id)value
{
  if (![value isKindOfClass:[NSData class]]) return nil;
  NSSet *classes = [NSSet setWithObjects:[ODataGeographyPoint class], [NSArray class], [NSNull class], nil];
  return [NSKeyedUnarchiver unarchivedObjectOfClasses:classes fromData:value error:NULL];
}

@end

@implementation ODataGeoDistanceExpression

+ (instancetype)expressionForDistanceFrom:(NSExpression *)from to:(NSExpression *)to
{
  ODataGeoDistanceExpression *e = [[self alloc] initWithExpressionType:NSFunctionExpressionType];
  e->_from = from;
  e->_to = to;
  return e;
}

+ (instancetype)expressionForDistanceFromKeyPath:(NSString *)keyPath toPoint:(ODataGeographyPoint *)point
{
  return [self expressionForDistanceFrom:[NSExpression expressionForKeyPath:keyPath] to:[NSExpression expressionForConstantValue:point]];
}

+ (BOOL)supportsSecureCoding
{
  return YES;
}

// An end: a key path or a constant point, which is all it is made of.
+ (NSExpression *)endIn:(NSCoder *)coder named:(NSString *)name
{
  NSString *keyPath = [coder decodeObjectOfClass:[NSString class] forKey:[name stringByAppendingString:@"KeyPath"]];
  if (keyPath) return [NSExpression expressionForKeyPath:keyPath];
  return [NSExpression expressionForConstantValue:[coder decodeObjectOfClass:[ODataGeographyPoint class] forKey:[name stringByAppendingString:@"Point"]]];
}

+ (void)encodeEnd:(NSExpression *)end named:(NSString *)name with:(NSCoder *)coder
{
  if (end.expressionType == NSKeyPathExpressionType) {
    [coder encodeObject:end.keyPath forKey:[name stringByAppendingString:@"KeyPath"]];
  } else if (end.expressionType == NSConstantValueExpressionType && [end.constantValue isKindOfClass:[ODataGeographyPoint class]]) {
    [coder encodeObject:end.constantValue forKey:[name stringByAppendingString:@"Point"]];
  }
}

- (instancetype)initWithCoder:(NSCoder *)coder
{
  self = [super initWithExpressionType:NSFunctionExpressionType];
  if (!self) return nil;
  _from = [ODataGeoDistanceExpression endIn:coder named:@"ODataFrom"];
  _to = [ODataGeoDistanceExpression endIn:coder named:@"ODataTo"];
  return self;
}

- (void)encodeWithCoder:(NSCoder *)coder
{
  [ODataGeoDistanceExpression encodeEnd:self.from named:@"ODataFrom" with:coder];
  [ODataGeoDistanceExpression encodeEnd:self.to named:@"ODataTo" with:coder];
}

// Immutable, as expressions are.
- (id)copyWithZone:(NSZone *)zone
{
  return self;
}

- (NSString *)function
{
  return @"geo.distance";
}

- (NSArray *)arguments
{
  return @[ self.from, self.to ];
}

- (BOOL)isEqual:(id)other
{
  if (other == self) return YES;
  if (![other isKindOfClass:[ODataGeoDistanceExpression class]]) return NO;
  ODataGeoDistanceExpression *o = other;
  return [o.from isEqual:self.from] && [o.to isEqual:self.to];
}

- (NSUInteger)hash
{
  return self.from.hash ^ (self.to.hash * 31);
}

- (NSString *)description
{
  return [NSString stringWithFormat:@"geo.distance(%@, %@)", self.from, self.to];
}

- (NSString *)predicateFormat
{
  return self.description;
}

// An end's point: a point, or the coordinates a composite attribute keeps.
- (ODataGeographyPoint *)pointAt:(NSExpression *)end object:(id)object context:(NSMutableDictionary *)context
{
  id value = [end expressionValueWithObject:object context:context];
  if ([value isKindOfClass:[ODataGeographyPoint class]]) return value;
  return [ODataGeographyPoint pointWithCoordinates:value];
}

- (id)expressionValueWithObject:(id)object context:(NSMutableDictionary *)context
{
  ODataGeographyPoint *from = [self pointAt:self.from object:object context:context];
  ODataGeographyPoint *to = [self pointAt:self.to object:object context:context];
  return from && to ? @([from distanceToPoint:to]) : nil;
}

@end
