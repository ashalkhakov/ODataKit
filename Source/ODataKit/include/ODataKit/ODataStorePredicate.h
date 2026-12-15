// ODataKit — a predicate in the words of a store that reads inside values.
// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// ODataPredicateBuilder writes any, all and $count over a collection of
// values, and geo.distance, as expressions evaluated over objects: every
// Core Data can do that. FreeCoreData's SQL stores can ask the same of the
// database, where the model says how the value is kept:
//
//   a collection of values   a Transformable attribute, its userInfo
//                            naming the elements' type (CDArrayElementType:
//                            String, Integer 32, Double, ...)
//   a point                  a composite attribute of latitude and
//                            longitude (ODataGeographyPoint.h)
//
// and where the predicate is in the few forms they translate. This says
// one the builder made in those forms. It means the same, for an attribute
// that has no array and for an element that is null too: SQL has three
// truths where a predicate has two, so what is null is asked apart.
//
// Whether a store then does answer it is the store's to say.

#pragma once
#import <Foundation/Foundation.h>
#import "OISCoreData.h"

NS_ASSUME_NONNULL_BEGIN

@interface ODataStorePredicate : NSObject

// Whether a predicate has anything in it to be said another way: one that
// has not is a store's as it is.
+ (BOOL)predicateReadsInsideValues:(nullable NSPredicate *)predicate;

// The predicate, of objects of the entity, in those forms: itself when it
// reads inside no value; nil when there is no such form of it (elements
// compared with another property, a distance between two attributes, a
// point kept as an archive, arithmetic on a $count or a distance).
+ (nullable NSPredicate *)storePredicateForPredicate:(NSPredicate *)predicate entity:(NSEntityDescription *)entity;

// A geo.distance (ODataGeoDistanceExpression) likewise, to select and sort
// by; nil for any other expression.
+ (nullable NSExpression *)storeExpressionForDistance:(NSExpression *)distance entity:(NSEntityDescription *)entity;

@end

NS_ASSUME_NONNULL_END
