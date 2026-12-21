// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later

#import "ODWNewRequestSheet.h"
#import "ODWServices.h"
#import "ODWServiceSheet.h"
#import "ODWTemplates.h"
#import <ODataKit/ODataSchema.h>

const NSInteger ODWNewRequestCall = 6;

@interface ODWNewRequestSheet ()
@property (nonatomic, readwrite, strong) IBOutlet NSWindow *sheet;
@property (nonatomic, readwrite, weak) IBOutlet NSPopUpButton *servicePopup;
@property (nonatomic, readwrite, weak) IBOutlet NSPopUpButton *requestPopup;
@property (nonatomic, readwrite, weak) IBOutlet NSTextField *targetLabel;
@property (nonatomic, readwrite, weak) IBOutlet NSPopUpButton *targetPopup;
@property (nonatomic, readwrite, weak) IBOutlet NSTextField *problemLabel;
@property (nonatomic, readwrite, weak) IBOutlet NSButton *createButton;
@property (nonatomic, readwrite, weak) IBOutlet NSButton *previousButton;
@end

@implementation ODWNewRequestSheet {
  NSArray *_nibObjects;
  NSWindow *_parent;
  void (^_done)(ODWService *, NSDictionary *, NSString *);
  __weak ODWServices *_services;
  ODWService *_service;
  ODWServiceSheet *_serviceSheet;
}

- (instancetype)initWithServices:(ODWServices *)services service:(ODWService *)service
{
  if (!(self = [super init])) return nil;
  NSArray *objects = nil;
  NSNib *nib = [[NSNib alloc] initWithNibNamed:@"ODWNewRequestSheet" bundle:[NSBundle bundleForClass:[ODWNewRequestSheet class]]];
  if (![nib instantiateWithOwner:self topLevelObjects:&objects] || !_sheet) return nil;
  _nibObjects = objects;
  _services = services;
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(servicesDidChange:)
                                               name:ODWServicesDidChangeNotification object:services];
  [self chooseService:service ?: services.services.firstObject];
  return self;
}

- (void)dealloc
{
  [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)beginSheetForWindow:(NSWindow *)window done:(void (^)(ODWService *, NSDictionary *, NSString *))done
{
  _done = [done copy];
  _parent = window;
  _previousButton.hidden = _previous == nil;
  if (window) {
    [window beginSheet:_sheet completionHandler:nil];
  } else {
    [_sheet center];
    [_sheet makeKeyAndOrderFront:nil];
  }
}

- (ODWService *)chosenService
{
  return _service;
}

- (void)chooseService:(ODWService *)service
{
  ODWServices *services = _services;
  _service = service;
  if (service && !service.connected && !service.connecting) [services connect:service];
  [self refresh];
}

- (void)servicesDidChange:(NSNotification *)notification
{
  (void)notification;
  ODWServices *services = _services;
  if (_service && ![services.services containsObject:_service]) _service = [services serviceNamed:_service.name];
  [self refresh];
}

- (BOOL)isCall
{
  return _requestPopup.selectedItem.tag == ODWNewRequestCall;
}

- (void)refresh
{
  ODWServices *services = _services;
  [_servicePopup removeAllItems];
  for (ODWService *each in services.services) {
    [_servicePopup addItemWithTitle:each.name];
    _servicePopup.lastItem.representedObject = each;
  }
  if (_service) [_servicePopup selectItemAtIndex:[_servicePopup indexOfItemWithRepresentedObject:_service]];

  BOOL call = [self isCall];
  NSString *chosen = _targetPopup.titleOfSelectedItem;
  NSArray<NSString *> *targets = _service.connected ? (call ? _service.operationNames : _service.entitySetNames) : @[];
  _targetLabel.stringValue = call ? @"Operation:" : @"Entity Set:";
  [_targetPopup removeAllItems];
  [_targetPopup addItemsWithTitles:targets];
  if (chosen && [targets containsObject:chosen]) [_targetPopup selectItemWithTitle:chosen];
  _targetPopup.enabled = targets.count > 0;

  if (!_service)
    _problemLabel.stringValue = @"This window has no services: add one, with its service root.";
  else if (_service.connecting)
    _problemLabel.stringValue = [NSString stringWithFormat:@"Connecting to %@…", _service.name];
  else if (!_service.connected)
    _problemLabel.stringValue = _service.failure ?: [NSString stringWithFormat:@"%@ is not connected.", _service.name];
  else if (targets.count == 0)
    _problemLabel.stringValue = call ? @"It has no functions or actions to call." : @"It serves no entity sets.";
  else
    _problemLabel.stringValue = @"";
  _createButton.enabled = [self chosenFile] != nil;
}

- (NSDictionary *)chosenFile
{
  ODataSchema *schema = _service.connected ? _service.connection.store.schema : nil;
  NSString *target = _targetPopup.titleOfSelectedItem;
  if (!schema || target.length == 0) return nil;
  if ([self isCall]) return ODWTemplateOfOperation(schema, target);
  return ODWTemplateOfEntitySet(schema, target, (ODWTemplate)_requestPopup.selectedItem.tag);
}

- (NSString *)chosenName
{
  NSString *target = _targetPopup.titleOfSelectedItem;
  if (target.length == 0) return nil;
  if ([self isCall]) return ODWTemplateNameOfOperation(target);
  return ODWTemplateNameOfEntitySet(target, (ODWTemplate)_requestPopup.selectedItem.tag);
}

- (IBAction)serviceChosen:(id)sender
{
  (void)sender;
  ODWService *service = _servicePopup.selectedItem.representedObject;
  if (service != _service) [self chooseService:service];
}

- (IBAction)requestChosen:(id)sender
{
  (void)sender;
  [self refresh];
}

- (IBAction)targetChosen:(id)sender
{
  (void)sender;
  _createButton.enabled = [self chosenFile] != nil;
}

- (IBAction)addService:(id)sender
{
  (void)sender;
  ODWServices *services = _services;
  __weak ODWNewRequestSheet *weak = self;
  _serviceSheet = [[ODWServiceSheet alloc] initWithService:nil inProject:services.workbench.project != nil];
  [_serviceSheet beginSheetForWindow:_sheet done:^(ODWService *added) {
    ODWNewRequestSheet *me = weak;
    if (!me) return;
    me->_serviceSheet = nil;
    if (!added) return;
    [services addService:added];
    [me chooseService:[services serviceNamed:added.name] ?: added];
  }];
}

- (void)endWithService:(ODWService *)service file:(NSDictionary *)file name:(NSString *)name
{
  void (^done)(ODWService *, NSDictionary *, NSString *) = _done;
  _done = nil;
  if (_parent) [_parent endSheet:_sheet];
  [_sheet orderOut:nil];
  if (done) done(service, file, name);
}

- (IBAction)create:(id)sender
{
  (void)sender;
  NSDictionary *file = [self chosenFile];
  if (!file) {
    NSBeep();
    return;
  }
  [self endWithService:_service file:file name:[self chosenName]];
}

- (IBAction)cancel:(id)sender
{
  (void)sender;
  [self endWithService:nil file:nil name:nil];
}

- (IBAction)goPrevious:(id)sender
{
  (void)sender;
  void (^previous)(void) = _previous;
  [self endWithService:nil file:nil name:nil];
  if (previous) previous();
}

@end
