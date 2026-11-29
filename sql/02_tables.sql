/* TABLES: staging, control, test records, star and snowflake
   Run once. */

/* ==================== PART 1 of 3: etl, lab and stg tables ==================== */
/* Creates the load-control tables (etl), the LAB test source tables (lab)
   and the staging tables (stg).

   lab.* has the same columns as src.* plus the change information.
   stg.* has the same columns as src.* plus the batch information.

   ChangeSeq rule:  explicit LAB change in batch N = N*1000 + n   (n = 1, 2, 3, ...)
                    copy of a record in batch N    = N*1000
   So (source key, ChangeSeq) is unique, and ChangeSeq < N*1000 means "an earlier batch".
   DupNo numbers repeated rows with the same source key, so duplicates can be kept and rejected. */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
/* ---------- load control ---------- */
CREATE TABLE etl.Batch (
    BatchID      INT           NOT NULL CONSTRAINT PK_Batch PRIMARY KEY,
    BatchName    VARCHAR(10)   NOT NULL CONSTRAINT UQ_Batch_Name UNIQUE,
    PurchaseFrom DATE          NULL,        -- inclusive. NULL = no real Olist orders
    PurchaseTo   DATE          NULL,        -- exclusive
    Description  NVARCHAR(200) NOT NULL);

CREATE TABLE etl.LoadState (               -- one row: the last successfully processed batch
    StateID               TINYINT      NOT NULL CONSTRAINT PK_LoadState PRIMARY KEY
                                       CONSTRAINT CK_LoadState_OneRow CHECK (StateID = 1),
    LastSuccessfulBatchID INT          NOT NULL,
    UpdatedAt             DATETIME2(3) NOT NULL);
INSERT etl.LoadState VALUES (1, 0, SYSDATETIME());

CREATE TABLE etl.LoadLog (                 -- one row per attempt
    RunID        INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_LoadLog PRIMARY KEY,
    BatchID      INT            NOT NULL,
    IsForced     BIT            NOT NULL,
    StartTime    DATETIME2(3)   NOT NULL,
    EndTime      DATETIME2(3)   NULL,
    Status       VARCHAR(10)    NOT NULL CONSTRAINT CK_LoadLog_Status
                                CHECK (Status IN ('Running', 'Success', 'Failed', 'Skipped')),
    RowsStaged   INT            NULL,
    RowsInserted INT            NULL,
    RowsUpdated  INT            NULL,
    RowsRejected INT            NULL,
    ErrorText    NVARCHAR(4000) NULL);

CREATE TABLE etl.LoadLogDetail (           -- counts per target table
    RunID        INT           NOT NULL,
    TargetTable  NVARCHAR(128) NOT NULL,
    RowsInserted INT           NOT NULL,
    RowsUpdated  INT           NOT NULL,
    RowsRejected INT           NOT NULL,
    CONSTRAINT PK_LoadLogDetail PRIMARY KEY (RunID, TargetTable));

CREATE TABLE etl.DataIssue (               -- rejected rows, ignored changes and warnings
    IssueID   INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_DataIssue PRIMARY KEY,
    RunID     INT           NOT NULL,
    BatchID   INT           NOT NULL,
    TableName NVARCHAR(128) NOT NULL,
    SourceKey NVARCHAR(200) NULL,
    IssueType VARCHAR(20)   NOT NULL CONSTRAINT CK_DataIssue_Type
                            CHECK (IssueType IN ('REJECT', 'DUPLICATE', 'SCD0_IGNORED', 'WARNING')),
    Reason    NVARCHAR(400) NOT NULL,
    RowData   NVARCHAR(MAX) NULL,
    LoggedAt  DATETIME2(3)  NOT NULL CONSTRAINT DF_DataIssue_LoggedAt DEFAULT SYSDATETIME());
GO
/* ---------- LAB test source: ordered change records ---------- */
CREATE TABLE lab.Customers (
    customer_id NVARCHAR(64) NOT NULL, customer_unique_id NVARCHAR(64), customer_zip_code_prefix NVARCHAR(10),
    customer_city NVARCHAR(100), customer_state NVARCHAR(10),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, Operation VARCHAR(10) NOT NULL, EffectiveAt DATETIME2(0) NULL,
    PRIMARY KEY (customer_id, ChangeSeq));

CREATE TABLE lab.Orders (
    order_id NVARCHAR(64) NOT NULL, customer_id NVARCHAR(64), order_status NVARCHAR(20),
    order_purchase_timestamp NVARCHAR(30), order_approved_at NVARCHAR(30),
    order_delivered_carrier_date NVARCHAR(30), order_delivered_customer_date NVARCHAR(30),
    order_estimated_delivery_date NVARCHAR(30),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, Operation VARCHAR(10) NOT NULL, EffectiveAt DATETIME2(0) NULL,
    PRIMARY KEY (order_id, ChangeSeq));

CREATE TABLE lab.OrderItems (
    order_id NVARCHAR(64) NOT NULL, order_item_id NVARCHAR(10) NOT NULL, product_id NVARCHAR(64),
    seller_id NVARCHAR(64), shipping_limit_date NVARCHAR(30), price NVARCHAR(30), freight_value NVARCHAR(30),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, Operation VARCHAR(10) NOT NULL, EffectiveAt DATETIME2(0) NULL,
    PRIMARY KEY (order_id, order_item_id, ChangeSeq));

CREATE TABLE lab.Products (
    product_id NVARCHAR(64) NOT NULL, product_category_name NVARCHAR(100), product_name_lenght NVARCHAR(10),
    product_description_lenght NVARCHAR(10), product_photos_qty NVARCHAR(10), product_weight_g NVARCHAR(10),
    product_length_cm NVARCHAR(10), product_height_cm NVARCHAR(10), product_width_cm NVARCHAR(10),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, Operation VARCHAR(10) NOT NULL, EffectiveAt DATETIME2(0) NULL,
    PRIMARY KEY (product_id, ChangeSeq));

CREATE TABLE lab.Sellers (
    seller_id NVARCHAR(64) NOT NULL, seller_zip_code_prefix NVARCHAR(10), seller_city NVARCHAR(100),
    seller_state NVARCHAR(10),
    original_seller_state NVARCHAR(10),      -- extra technical column, used to test SCD Type 0
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, Operation VARCHAR(10) NOT NULL, EffectiveAt DATETIME2(0) NULL,
    PRIMARY KEY (seller_id, ChangeSeq));

CREATE TABLE lab.CategoryTranslation (
    product_category_name NVARCHAR(100) NOT NULL, product_category_name_english NVARCHAR(100),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, Operation VARCHAR(10) NOT NULL, EffectiveAt DATETIME2(0) NULL,
    PRIMARY KEY (product_category_name, ChangeSeq));

CREATE TABLE lab.Payments (
    order_id NVARCHAR(64) NOT NULL, payment_sequential NVARCHAR(10) NOT NULL, payment_type NVARCHAR(30),
    payment_installments NVARCHAR(10), payment_value NVARCHAR(30),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, Operation VARCHAR(10) NOT NULL, EffectiveAt DATETIME2(0) NULL,
    PRIMARY KEY (order_id, payment_sequential, ChangeSeq));

CREATE TABLE lab.Reviews (
    review_id NVARCHAR(64) NOT NULL, order_id NVARCHAR(64) NOT NULL, review_score NVARCHAR(10),
    review_comment_title NVARCHAR(200), review_comment_message NVARCHAR(1000),
    review_creation_date NVARCHAR(30), review_answer_timestamp NVARCHAR(30),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, Operation VARCHAR(10) NOT NULL, EffectiveAt DATETIME2(0) NULL,
    PRIMARY KEY (review_id, order_id, ChangeSeq));
GO
/* ---------- staging ---------- */
CREATE TABLE stg.Customers (
    customer_id NVARCHAR(64), customer_unique_id NVARCHAR(64), customer_zip_code_prefix NVARCHAR(10),
    customer_city NVARCHAR(100), customer_state NVARCHAR(10),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, DupNo INT NOT NULL, Operation VARCHAR(10) NOT NULL,
    IsTestData BIT NOT NULL, EffectiveAt DATETIME2(0) NULL, RejectReason NVARCHAR(400) NULL,
    ReceivedAt DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(),
    CONSTRAINT UQ_stg_Customers UNIQUE (customer_id, ChangeSeq, DupNo));

CREATE TABLE stg.Orders (
    order_id NVARCHAR(64), customer_id NVARCHAR(64), order_status NVARCHAR(20),
    order_purchase_timestamp NVARCHAR(30), order_approved_at NVARCHAR(30),
    order_delivered_carrier_date NVARCHAR(30), order_delivered_customer_date NVARCHAR(30),
    order_estimated_delivery_date NVARCHAR(30),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, DupNo INT NOT NULL, Operation VARCHAR(10) NOT NULL,
    IsTestData BIT NOT NULL, EffectiveAt DATETIME2(0) NULL, RejectReason NVARCHAR(400) NULL,
    ReceivedAt DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(),
    CONSTRAINT UQ_stg_Orders UNIQUE (order_id, ChangeSeq, DupNo));

CREATE TABLE stg.OrderItems (
    order_id NVARCHAR(64), order_item_id NVARCHAR(10), product_id NVARCHAR(64), seller_id NVARCHAR(64),
    shipping_limit_date NVARCHAR(30), price NVARCHAR(30), freight_value NVARCHAR(30),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, DupNo INT NOT NULL, Operation VARCHAR(10) NOT NULL,
    IsTestData BIT NOT NULL, EffectiveAt DATETIME2(0) NULL, RejectReason NVARCHAR(400) NULL,
    ReceivedAt DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(),
    CONSTRAINT UQ_stg_OrderItems UNIQUE (order_id, order_item_id, ChangeSeq, DupNo));

CREATE TABLE stg.Products (
    product_id NVARCHAR(64), product_category_name NVARCHAR(100), product_name_lenght NVARCHAR(10),
    product_description_lenght NVARCHAR(10), product_photos_qty NVARCHAR(10), product_weight_g NVARCHAR(10),
    product_length_cm NVARCHAR(10), product_height_cm NVARCHAR(10), product_width_cm NVARCHAR(10),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, DupNo INT NOT NULL, Operation VARCHAR(10) NOT NULL,
    IsTestData BIT NOT NULL, EffectiveAt DATETIME2(0) NULL, RejectReason NVARCHAR(400) NULL,
    ReceivedAt DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(),
    CONSTRAINT UQ_stg_Products UNIQUE (product_id, ChangeSeq, DupNo));

CREATE TABLE stg.Sellers (
    seller_id NVARCHAR(64), seller_zip_code_prefix NVARCHAR(10), seller_city NVARCHAR(100),
    seller_state NVARCHAR(10), original_seller_state NVARCHAR(10),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, DupNo INT NOT NULL, Operation VARCHAR(10) NOT NULL,
    IsTestData BIT NOT NULL, EffectiveAt DATETIME2(0) NULL, RejectReason NVARCHAR(400) NULL,
    ReceivedAt DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(),
    CONSTRAINT UQ_stg_Sellers UNIQUE (seller_id, ChangeSeq, DupNo));

CREATE TABLE stg.CategoryTranslation (
    product_category_name NVARCHAR(100), product_category_name_english NVARCHAR(100),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, DupNo INT NOT NULL, Operation VARCHAR(10) NOT NULL,
    IsTestData BIT NOT NULL, EffectiveAt DATETIME2(0) NULL, RejectReason NVARCHAR(400) NULL,
    ReceivedAt DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(),
    CONSTRAINT UQ_stg_CategoryTranslation UNIQUE (product_category_name, ChangeSeq, DupNo));

CREATE TABLE stg.Payments (
    order_id NVARCHAR(64), payment_sequential NVARCHAR(10), payment_type NVARCHAR(30),
    payment_installments NVARCHAR(10), payment_value NVARCHAR(30),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, DupNo INT NOT NULL, Operation VARCHAR(10) NOT NULL,
    IsTestData BIT NOT NULL, EffectiveAt DATETIME2(0) NULL, RejectReason NVARCHAR(400) NULL,
    ReceivedAt DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(),
    CONSTRAINT UQ_stg_Payments UNIQUE (order_id, payment_sequential, ChangeSeq, DupNo));

CREATE TABLE stg.Reviews (
    review_id NVARCHAR(64), order_id NVARCHAR(64), review_score NVARCHAR(10),
    review_comment_title NVARCHAR(200), review_comment_message NVARCHAR(1000),
    review_creation_date NVARCHAR(30), review_answer_timestamp NVARCHAR(30),
    BatchID INT NOT NULL, ChangeSeq INT NOT NULL, DupNo INT NOT NULL, Operation VARCHAR(10) NOT NULL,
    IsTestData BIT NOT NULL, EffectiveAt DATETIME2(0) NULL, RejectReason NVARCHAR(400) NULL,
    ReceivedAt DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(),
    CONSTRAINT UQ_stg_Reviews UNIQUE (review_id, order_id, ChangeSeq, DupNo));
GO
-- Each batch is read by BatchID.
CREATE CLUSTERED INDEX CIX_stg_Customers           ON stg.Customers (BatchID, customer_id);
CREATE CLUSTERED INDEX CIX_stg_Orders              ON stg.Orders (BatchID, order_id);
CREATE CLUSTERED INDEX CIX_stg_OrderItems          ON stg.OrderItems (BatchID, order_id);
CREATE CLUSTERED INDEX CIX_stg_Products            ON stg.Products (BatchID, product_id);
CREATE CLUSTERED INDEX CIX_stg_Sellers             ON stg.Sellers (BatchID, seller_id);
CREATE CLUSTERED INDEX CIX_stg_CategoryTranslation ON stg.CategoryTranslation (BatchID, product_category_name);
CREATE CLUSTERED INDEX CIX_stg_Payments            ON stg.Payments (BatchID, order_id);
CREATE CLUSTERED INDEX CIX_stg_Reviews             ON stg.Reviews (BatchID, order_id);
GO
/* Batch manifest: every record received, with its operation and change sequence. */
CREATE VIEW etl.vwBatchManifest AS
SELECT BatchID, 'Customers' AS TableName, CONCAT(customer_id, '') AS SourceKey, Operation, ChangeSeq, EffectiveAt, IsTestData FROM stg.Customers
UNION ALL SELECT BatchID, 'Orders', CONCAT(order_id, ''), Operation, ChangeSeq, EffectiveAt, IsTestData FROM stg.Orders
UNION ALL SELECT BatchID, 'OrderItems', CONCAT(order_id, ':', order_item_id), Operation, ChangeSeq, EffectiveAt, IsTestData FROM stg.OrderItems
UNION ALL SELECT BatchID, 'Products', CONCAT(product_id, ''), Operation, ChangeSeq, EffectiveAt, IsTestData FROM stg.Products
UNION ALL SELECT BatchID, 'Sellers', CONCAT(seller_id, ''), Operation, ChangeSeq, EffectiveAt, IsTestData FROM stg.Sellers
UNION ALL SELECT BatchID, 'CategoryTranslation', CONCAT(product_category_name, ''), Operation, ChangeSeq, EffectiveAt, IsTestData FROM stg.CategoryTranslation
UNION ALL SELECT BatchID, 'Payments', CONCAT(order_id, ':', payment_sequential), Operation, ChangeSeq, EffectiveAt, IsTestData FROM stg.Payments
UNION ALL SELECT BatchID, 'Reviews', CONCAT(review_id, ':', order_id), Operation, ChangeSeq, EffectiveAt, IsTestData FROM stg.Reviews;
GO

/* ==================== PART 2 of 3: batches B1-B3 and LAB records ==================== */
/* BATCH PREPARATION: defines batches B1-B3 and creates the fictional LAB records.
   The real Olist rows are not copied here: etl.usp_ExtractBatch takes them from src
   by the purchase-date range of the batch (start inclusive, end exclusive).
   The values are fixed, so the same inputs are rebuilt after every reset.
   LAB records are test data only. They are not real business data.
   The X1 records are created later by 08_track_b.sql.                              */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
DELETE FROM lab.Customers           WHERE BatchID IN (1, 2, 3);
DELETE FROM lab.Orders              WHERE BatchID IN (1, 2, 3);
DELETE FROM lab.OrderItems          WHERE BatchID IN (1, 2, 3);
DELETE FROM lab.Products            WHERE BatchID IN (1, 2, 3);
DELETE FROM lab.Sellers             WHERE BatchID IN (1, 2, 3);
DELETE FROM lab.CategoryTranslation WHERE BatchID IN (1, 2, 3);
DELETE FROM lab.Payments            WHERE BatchID IN (1, 2, 3);
DELETE FROM lab.Reviews             WHERE BatchID IN (1, 2, 3);
DELETE FROM etl.Batch               WHERE BatchID IN (1, 2, 3);

INSERT etl.Batch (BatchID, BatchName, PurchaseFrom, PurchaseTo, Description) VALUES
 (1, 'B1', '2017-01-01', '2018-01-01', N'Initial full load: orders purchased in 2017 + initial LAB records'),
 (2, 'B2', '2018-01-01', '2018-07-01', N'Incremental: 2018-01 to 2018-06 + SCD Type 0, 1 and 2 changes'),
 (3, 'B3', '2018-07-01', '2018-09-01', N'Incremental: 2018-07 to 2018-08 + late LAB order + LAB correction');

/* ---------- B1: initial LAB records ---------- */
INSERT lab.CategoryTranslation (product_category_name, product_category_name_english, BatchID, ChangeSeq, Operation)
VALUES (N'lab_training', N'Traning', 1, 1001, 'insert');          -- spelling mistake on purpose

INSERT lab.Sellers (seller_id, seller_city, seller_state, original_seller_state, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_SELLER_01', N'sao paulo', N'SP', N'SP', 1, 1002, 'insert');

INSERT lab.Products (product_id, product_category_name, product_weight_g, product_length_cm, product_height_cm, product_width_cm,
                     BatchID, ChangeSeq, Operation)
VALUES (N'LAB_PRODUCT_01', N'lab_training', N'1000', N'10', N'10', N'10', 1, 1003, 'insert');

INSERT lab.Customers (customer_id, customer_unique_id, customer_city, customer_state, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_CUST_01', N'LAB_CUSTOMER_01', N'sao paulo', N'SP', 1, 1004, 'insert');

INSERT lab.Orders (order_id, customer_id, order_status, order_purchase_timestamp, order_approved_at,
                   order_delivered_carrier_date, order_delivered_customer_date, order_estimated_delivery_date,
                   BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_01', N'LAB_CUST_01', N'delivered', N'2017-06-10 10:00:00', N'2017-06-10 11:00:00',
        N'2017-06-11 10:00:00', N'2017-06-15 10:00:00', N'2017-06-16 10:00:00', 1, 1005, 'insert');

INSERT lab.OrderItems (order_id, order_item_id, product_id, seller_id, price, freight_value, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_01', N'1', N'LAB_PRODUCT_01', N'LAB_SELLER_01', N'100.00', N'10.00', 1, 1006, 'insert');

INSERT lab.Payments (order_id, payment_sequential, payment_type, payment_installments, payment_value, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_01', N'1', N'credit_card', N'1', N'110.00', 1, 1007, 'insert');

INSERT lab.Reviews (review_id, order_id, review_score, review_creation_date, review_answer_timestamp, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_REVIEW_01', N'LAB_ORDER_01', N'4', N'2017-06-16 10:00:00', N'2017-06-16 10:00:00', 1, 1008, 'insert');

/* ---------- B2: SCD changes + LAB_ORDER_02 ---------- */
-- Type 1: correct the English category label.
INSERT lab.CategoryTranslation (product_category_name, product_category_name_english, BatchID, ChangeSeq, Operation)
VALUES (N'lab_training', N'Training', 2, 2001, 'update');

-- Type 2: the seller moves to Rio de Janeiro. Type 0: the same record tries to change the original state.
INSERT lab.Sellers (seller_id, seller_city, seller_state, original_seller_state, BatchID, ChangeSeq, Operation, EffectiveAt)
VALUES (N'LAB_SELLER_01', N'rio de janeiro', N'RJ', N'RJ', 2, 2002, 'update', '2018-01-01 00:00:00');

INSERT lab.Products (product_id, product_category_name, product_weight_g, product_length_cm, product_height_cm, product_width_cm,
                     BatchID, ChangeSeq, Operation)
VALUES (N'LAB_PRODUCT_02', N'lab_training', N'2000', N'10', N'10', N'10', 2, 2003, 'insert');

INSERT lab.Customers (customer_id, customer_unique_id, customer_city, customer_state, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_CUST_02', N'LAB_CUSTOMER_01', N'sao paulo', N'SP', 2, 2004, 'insert');

INSERT lab.Orders (order_id, customer_id, order_status, order_purchase_timestamp, order_approved_at,
                   order_delivered_carrier_date, order_delivered_customer_date, order_estimated_delivery_date,
                   BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_02', N'LAB_CUST_02', N'delivered', N'2018-02-10 10:00:00', N'2018-02-10 11:00:00',
        N'2018-02-11 10:00:00', N'2018-02-15 10:00:00', N'2018-02-14 10:00:00', 2, 2005, 'insert');

INSERT lab.OrderItems (order_id, order_item_id, product_id, seller_id, price, freight_value, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_02', N'1', N'LAB_PRODUCT_02', N'LAB_SELLER_01', N'200.00', N'20.00', 2, 2006, 'insert');

INSERT lab.Payments (order_id, payment_sequential, payment_type, payment_installments, payment_value, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_02', N'1', N'credit_card', N'1', N'220.00', 2, 2007, 'insert');

INSERT lab.Reviews (review_id, order_id, review_score, review_creation_date, review_answer_timestamp, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_REVIEW_02', N'LAB_ORDER_02', N'2', N'2018-02-16 10:00:00', N'2018-02-16 10:00:00', 2, 2008, 'insert');

/* ---------- B3: late order (purchased in 2017) + correction of LAB_ORDER_01 ---------- */
INSERT lab.Customers (customer_id, customer_unique_id, customer_city, customer_state, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_CUST_03', N'LAB_CUSTOMER_01', N'sao paulo', N'SP', 3, 3001, 'insert');

INSERT lab.Orders (order_id, customer_id, order_status, order_purchase_timestamp, order_approved_at,
                   order_delivered_carrier_date, order_delivered_customer_date, order_estimated_delivery_date,
                   BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_03', N'LAB_CUST_03', N'delivered', N'2017-11-10 10:00:00', N'2017-11-10 11:00:00',
        N'2017-11-11 10:00:00', N'2017-11-15 10:00:00', N'2017-11-16 10:00:00', 3, 3002, 'insert');

INSERT lab.OrderItems (order_id, order_item_id, product_id, seller_id, price, freight_value, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_03', N'1', N'LAB_PRODUCT_01', N'LAB_SELLER_01', N'300.00', N'30.00', 3, 3003, 'insert'),
       (N'LAB_ORDER_01', N'1', N'LAB_PRODUCT_01', N'LAB_SELLER_01', N'110.00', N'10.00', 3, 3004, 'update');

INSERT lab.Payments (order_id, payment_sequential, payment_type, payment_installments, payment_value, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_ORDER_03', N'1', N'credit_card', N'1', N'330.00', 3, 3005, 'insert'),
       (N'LAB_ORDER_01', N'1', N'credit_card', N'1', N'120.00', 3, 3006, 'update');

INSERT lab.Reviews (review_id, order_id, review_score, review_creation_date, review_answer_timestamp, BatchID, ChangeSeq, Operation)
VALUES (N'LAB_REVIEW_03', N'LAB_ORDER_03', N'5', N'2017-11-16 10:00:00', N'2017-11-16 10:00:00', 3, 3007, 'insert');

SELECT BatchID, BatchName, PurchaseFrom, PurchaseTo, Description FROM etl.Batch ORDER BY BatchID;
GO

/* ==================== PART 3 of 3: dw and sf tables, calendar ==================== */
/* Creates the Star Schema (dw), the track B table, the Snowflake alternative (sf),
   the unknown members (key 0) and the calendar.

   Unknown member (key 0): used when a descriptive value is missing but the fact is valid. */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;   -- required for the filtered index on DimSeller
SET ANSI_NULLS ON;
GO
CREATE TABLE dw.DimDate (
    DateKey        INT      NOT NULL CONSTRAINT PK_DimDate PRIMARY KEY,   -- YYYYMMDD, 0 = unknown
    DateValue      DATE     NULL,
    [Day]          TINYINT  NULL,
    [Month]        TINYINT  NULL,
    [Quarter]      TINYINT  NULL,
    [Year]         SMALLINT NULL,
    MonthStartDate DATE     NULL);

CREATE TABLE dw.DimProduct (
    ProductKey      INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_DimProduct PRIMARY KEY,
    ProductID       VARCHAR(64)   NOT NULL CONSTRAINT UQ_DimProduct_ID UNIQUE,
    CategoryCode    NVARCHAR(100) NULL,
    CategoryLabelEN NVARCHAR(100) NOT NULL,    -- SCD Type 1
    WeightG         INT NULL,
    LengthCm        INT NULL,
    HeightCm        INT NULL,
    WidthCm         INT NULL,
    InsertedBatchID INT NOT NULL,
    LastBatchID     INT NOT NULL,
    LoadedAt        DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(),
    UpdatedAt       DATETIME2(3) NULL);

CREATE TABLE dw.DimCustomer (
    CustomerKey        INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_DimCustomer PRIMARY KEY,
    BusinessCustomerID VARCHAR(64) NOT NULL CONSTRAINT UQ_DimCustomer_ID UNIQUE,  -- customer_unique_id
    InsertedBatchID    INT NOT NULL,
    LoadedAt           DATETIME2(3) NOT NULL DEFAULT SYSDATETIME());

CREATE TABLE dw.DimDeliveryLocation (
    DeliveryLocationKey INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_DimDeliveryLocation PRIMARY KEY,
    City                NVARCHAR(100) NOT NULL,
    State               VARCHAR(10)   NOT NULL,
    InsertedBatchID     INT NOT NULL,
    LoadedAt            DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(),
    CONSTRAINT UQ_DimDeliveryLocation UNIQUE (City, State));

-- One row per VERSION of a seller (SCD Type 2). OriginalSellerState is SCD Type 0.
CREATE TABLE dw.DimSeller (
    SellerKey           INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_DimSeller PRIMARY KEY,
    SellerID            VARCHAR(64)   NOT NULL,
    City                NVARCHAR(100) NULL,
    State               VARCHAR(10)   NULL,
    OriginalSellerState VARCHAR(10)   NULL,
    ValidFrom           DATETIME2(0)  NOT NULL,   -- inclusive
    ValidTo             DATETIME2(0)  NOT NULL,   -- exclusive
    IsCurrent           BIT           NOT NULL,
    InsertedBatchID     INT NOT NULL,
    LastBatchID         INT NOT NULL,
    LoadedAt            DATETIME2(3) NOT NULL DEFAULT SYSDATETIME(),
    UpdatedAt           DATETIME2(3) NULL,
    CONSTRAINT CK_DimSeller_Period  CHECK (ValidFrom < ValidTo),
    CONSTRAINT CK_DimSeller_Current CHECK ((IsCurrent = 1 AND ValidTo = '9999-12-31')
                                        OR (IsCurrent = 0 AND ValidTo < '9999-12-31')),
    CONSTRAINT UQ_DimSeller_Version UNIQUE (SellerID, ValidFrom));
-- Exactly one current row per seller.
CREATE UNIQUE INDEX UX_DimSeller_Current ON dw.DimSeller (SellerID) WHERE IsCurrent = 1;

-- Grain: one row per item in a delivered order.
CREATE TABLE dw.FactSales (
    SalesKey            INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_FactSales PRIMARY KEY,
    OrderID             VARCHAR(64)   NOT NULL,
    OrderItemID         INT           NOT NULL,
    PurchaseDateKey     INT           NOT NULL CONSTRAINT FK_FactSales_Date     REFERENCES dw.DimDate (DateKey),
    PurchaseTimestamp   DATETIME2(0)  NOT NULL,
    ProductKey          INT           NOT NULL CONSTRAINT FK_FactSales_Product  REFERENCES dw.DimProduct (ProductKey),
    CustomerKey         INT           NOT NULL CONSTRAINT FK_FactSales_Customer REFERENCES dw.DimCustomer (CustomerKey),
    SellerKey           INT           NOT NULL CONSTRAINT FK_FactSales_Seller   REFERENCES dw.DimSeller (SellerKey),
    DeliveryLocationKey INT           NOT NULL CONSTRAINT FK_FactSales_Location REFERENCES dw.DimDeliveryLocation (DeliveryLocationKey),
    ItemSalesAmount     DECIMAL(18,2) NOT NULL CONSTRAINT CK_FactSales_Sales    CHECK (ItemSalesAmount >= 0),
    FreightAmount       DECIMAL(18,2) NOT NULL CONSTRAINT CK_FactSales_Freight  CHECK (FreightAmount >= 0),
    Quantity            TINYINT       NOT NULL CONSTRAINT DF_FactSales_Qty DEFAULT 1
                                               CONSTRAINT CK_FactSales_Qty CHECK (Quantity = 1),
    IsTestData          BIT           NOT NULL,
    InsertedBatchID     INT           NOT NULL,   -- load audit fields
    LastBatchID         INT           NOT NULL,
    LastRunID           INT           NOT NULL,
    LoadedAt            DATETIME2(3)  NOT NULL DEFAULT SYSDATETIME(),
    UpdatedAt           DATETIME2(3)  NULL,
    CONSTRAINT UQ_FactSales_Source UNIQUE (OrderID, OrderItemID));

-- Track B. Grain: one product, one purchase month, one IsTestData value.
CREATE TABLE dw.FactProductMonth (
    ProductKey         INT           NOT NULL CONSTRAINT FK_FactProductMonth_Product REFERENCES dw.DimProduct (ProductKey),
    MonthStartDateKey  INT           NOT NULL CONSTRAINT FK_FactProductMonth_Date    REFERENCES dw.DimDate (DateKey),
    IsTestData         BIT           NOT NULL,
    SalesAmount        DECIMAL(18,2) NOT NULL,
    FreightAmount      DECIMAL(18,2) NOT NULL,
    ItemCount          INT           NOT NULL,
    DistinctOrderCount INT           NOT NULL,   -- do NOT add this across products
    LastBatchID        INT           NOT NULL,
    RefreshedAt        DATETIME2(3)  NOT NULL DEFAULT SYSDATETIME(),
    CONSTRAINT PK_FactProductMonth PRIMARY KEY (ProductKey, MonthStartDateKey, IsTestData));
GO
/* ---------- Snowflake alternative: category is a separate table ---------- */
CREATE TABLE sf.DimCategory (
    CategoryKey     INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_sf_DimCategory PRIMARY KEY,
    CategoryCode    NVARCHAR(100) NULL CONSTRAINT UQ_sf_DimCategory_Code UNIQUE,
    CategoryLabelEN NVARCHAR(100) NOT NULL);

CREATE TABLE sf.DimProduct (
    ProductKey  INT NOT NULL CONSTRAINT PK_sf_DimProduct PRIMARY KEY     -- same key value as dw.DimProduct
                             CONSTRAINT FK_sf_DimProduct_Main REFERENCES dw.DimProduct (ProductKey),
    ProductID   VARCHAR(64) NOT NULL,
    CategoryKey INT NOT NULL CONSTRAINT FK_sf_DimProduct_Category REFERENCES sf.DimCategory (CategoryKey),
    WeightG     INT NULL,
    LengthCm    INT NULL,
    HeightCm    INT NULL,
    WidthCm     INT NULL);
GO
-- The same sales rows. Join them to sf.DimProduct with ProductKey.
CREATE VIEW sf.vwFactSales AS
SELECT SalesKey, OrderID, OrderItemID, PurchaseDateKey, PurchaseTimestamp, ProductKey, CustomerKey,
       SellerKey, DeliveryLocationKey, ItemSalesAmount, FreightAmount, Quantity, IsTestData
FROM dw.FactSales;
GO
/* ---------- unknown members ---------- */
INSERT dw.DimDate (DateKey, DateValue, [Day], [Month], [Quarter], [Year], MonthStartDate)
VALUES (0, NULL, NULL, NULL, NULL, NULL, NULL);

SET IDENTITY_INSERT dw.DimProduct ON;
INSERT dw.DimProduct (ProductKey, ProductID, CategoryCode, CategoryLabelEN, InsertedBatchID, LastBatchID)
VALUES (0, 'UNKNOWN', NULL, N'Unknown', 0, 0);
SET IDENTITY_INSERT dw.DimProduct OFF;

SET IDENTITY_INSERT dw.DimCustomer ON;
INSERT dw.DimCustomer (CustomerKey, BusinessCustomerID, InsertedBatchID) VALUES (0, 'UNKNOWN', 0);
SET IDENTITY_INSERT dw.DimCustomer OFF;

SET IDENTITY_INSERT dw.DimDeliveryLocation ON;
INSERT dw.DimDeliveryLocation (DeliveryLocationKey, City, State, InsertedBatchID) VALUES (0, N'unknown', '??', 0);
SET IDENTITY_INSERT dw.DimDeliveryLocation OFF;

SET IDENTITY_INSERT dw.DimSeller ON;
INSERT dw.DimSeller (SellerKey, SellerID, City, State, OriginalSellerState, ValidFrom, ValidTo, IsCurrent, InsertedBatchID, LastBatchID)
VALUES (0, 'UNKNOWN', N'unknown', '??', '??', '1900-01-01', '9999-12-31', 1, 0, 0);
SET IDENTITY_INSERT dw.DimSeller OFF;

SET IDENTITY_INSERT sf.DimCategory ON;
INSERT sf.DimCategory (CategoryKey, CategoryCode, CategoryLabelEN) VALUES (0, NULL, N'Unknown');
SET IDENTITY_INSERT sf.DimCategory OFF;

INSERT sf.DimProduct (ProductKey, ProductID, CategoryKey) VALUES (0, 'UNKNOWN', 0);
GO
/* ---------- calendar: covers purchase, delivery and review dates of the dataset ---------- */
WITH Days AS (
    SELECT CAST('2017-01-01' AS DATE) AS D
    UNION ALL
    SELECT DATEADD(DAY, 1, D) FROM Days WHERE D < '2018-12-31')
INSERT dw.DimDate (DateKey, DateValue, [Day], [Month], [Quarter], [Year], MonthStartDate)
SELECT CONVERT(INT, CONVERT(CHAR(8), D, 112)), D, DAY(D), MONTH(D), DATEPART(QUARTER, D), YEAR(D),
       DATEFROMPARTS(YEAR(D), MONTH(D), 1)
FROM Days
OPTION (MAXRECURSION 0);

SELECT COUNT(*) AS DimDateRows, MIN(DateValue) AS FirstDate, MAX(DateValue) AS LastDate FROM dw.DimDate;
GO
