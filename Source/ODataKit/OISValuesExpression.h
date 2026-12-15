// ODataKit — an attribute's collection of values, inside a predicate.
// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later

#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// An attribute's collection of values, as an array whatever the attribute
// holds: none for nil (OData has no null collection, Part 3 section 7.2.1:
// an attribute never given one is the empty one), so that counting it, and
// a SUBQUERY over it, never meet nil. Evaluated in memory only; what a
// store takes in its place, ODataStorePredicate says.
@interface OISValuesExpression : NSExpression
@property (nonatomic, strong) NSExpression *source;
// The elements' type: Edm.String of a Collection(Edm.String).
@property (nonatomic, copy, nullable) NSString *elementTypeName;
+ (instancetype)valuesOf:(NSExpression *)source elementType:(nullable NSString *)elementTypeName;
@end

NS_ASSUME_NONNULL_END
