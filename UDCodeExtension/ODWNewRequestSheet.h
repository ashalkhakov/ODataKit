// File › New › File from Template…'s Request options (ODWNewRequestSheet.xib),
// as Xcode's "Choose options for your new file": the window's service, the
// request (the navigator's Insert Request kinds, or a call), and the entity
// set or operation it is of. The service chosen is connected to list what it
// serves; a service is added here too (ODWServiceSheet).
// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later
#pragma once
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

@class ODWService, ODWServices;

// The Request popup's tag of a call (the others are ODWTemplate's).
FOUNDATION_EXPORT const NSInteger ODWNewRequestCall;

@interface ODWNewRequestSheet : NSObject

// Its service chosen to start with; nil: the first.
- (nullable instancetype)initWithServices:(ODWServices *)services service:(nullable ODWService *)service NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
// done: the service, the builder's file of the request and its name; nils
// when cancelled or gone back.
- (void)beginSheetForWindow:(nullable NSWindow *)window
                       done:(void (^)(ODWService *_Nullable service, NSDictionary *_Nullable file, NSString *_Nullable name))done;

// Previous (Xcode's): run after the sheet ends, to go back to the template
// chooser; nil: no Previous.
@property (nonatomic, copy, nullable) void (^previous)(void);

@property (nonatomic, readonly) NSWindow *sheet;
@property (nonatomic, weak, readonly) NSPopUpButton *servicePopup;
@property (nonatomic, weak, readonly) NSPopUpButton *requestPopup;
@property (nonatomic, weak, readonly) NSTextField *targetLabel;
@property (nonatomic, weak, readonly) NSPopUpButton *targetPopup;
@property (nonatomic, weak, readonly) NSTextField *problemLabel;
@property (nonatomic, weak, readonly) NSButton *createButton;
@property (nonatomic, weak, readonly) NSButton *previousButton;

@property (nonatomic, readonly, nullable) ODWService *chosenService;
// The service chosen, connected when it is not, what it serves listed.
- (void)chooseService:(nullable ODWService *)service;
// What the choices show, again (the service's connection come or failed).
- (void)refresh;
// The request chosen, as the builder's file; nil while there is none.
- (nullable NSDictionary *)chosenFile;
- (nullable NSString *)chosenName;

- (IBAction)serviceChosen:(nullable id)sender;
- (IBAction)requestChosen:(nullable id)sender;
- (IBAction)targetChosen:(nullable id)sender;
- (IBAction)addService:(nullable id)sender;
- (IBAction)create:(nullable id)sender;
- (IBAction)cancel:(nullable id)sender;
- (IBAction)goPrevious:(nullable id)sender;

@end

NS_ASSUME_NONNULL_END
