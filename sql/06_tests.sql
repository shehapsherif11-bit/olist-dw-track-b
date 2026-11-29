/* TESTS: reconciliation, SCD, integrity and data quality
   Run after 05_load.sql. */

/* ==================== PART 1 of 4: source versus warehouse ==================== */
DROP TABLE IF EXISTS #Check, #Batch;
GO
/* Reconciliation of REAL data (IsTestData = 0). Run after B3 (and again after X1 if wanted). */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
CREATE TABLE #Check (CheckName VARCHAR(100), Result VARCHAR(4));

PRINT '=== 1. Source versus warehouse versus independent reference, per batch ===';
-- Reference values were calculated directly from the CSV files, outside SQL Server.
WITH Reference AS (
    SELECT * FROM (VALUES
     (1, 49556, 5962902.01, 958633.23),
     (2, 46219, 5511595.02, 926690.83),
     (3, 14105, 1706530.10, 306768.82)) v (BatchID, Items, Sales, Freight)),
Source AS (
    SELECT b.BatchID, COUNT(*) AS Items, SUM(CONVERT(DECIMAL(18,2), i.price)) AS Sales,
           SUM(CONVERT(DECIMAL(18,2), i.freight_value)) AS Freight
    FROM etl.Batch b
    JOIN src.Orders o ON o.order_status = N'delivered'
         AND CONVERT(DATETIME2(0), o.order_purchase_timestamp) >= b.PurchaseFrom
         AND CONVERT(DATETIME2(0), o.order_purchase_timestamp) <  b.PurchaseTo
    JOIN src.OrderItems i ON i.order_id = o.order_id
    GROUP BY b.BatchID),
Warehouse AS (
    SELECT b.BatchID, COUNT(*) AS Items, SUM(f.ItemSalesAmount) AS Sales, SUM(f.FreightAmount) AS Freight
    FROM etl.Batch b
    JOIN dw.FactSales f ON f.IsTestData = 0
         AND f.PurchaseTimestamp >= b.PurchaseFrom AND f.PurchaseTimestamp < b.PurchaseTo
    GROUP BY b.BatchID)
SELECT r.BatchID, s.Items AS SourceItems, w.Items AS DwItems, r.Items AS RefItems,
       s.Sales AS SourceSales, w.Sales AS DwSales, r.Sales AS RefSales,
       s.Freight AS SourceFreight, w.Freight AS DwFreight, r.Freight AS RefFreight,
       IIF(s.Items = w.Items AND w.Items = r.Items AND s.Sales = w.Sales AND w.Sales = r.Sales
           AND s.Freight = w.Freight AND w.Freight = r.Freight, 'PASS', 'FAIL') AS Result
INTO #Batch
FROM Reference r
LEFT JOIN Source s    ON s.BatchID = r.BatchID
LEFT JOIN Warehouse w ON w.BatchID = r.BatchID;
SELECT * FROM #Batch ORDER BY BatchID;
INSERT #Check SELECT CONCAT('Batch ', BatchID, ' reconciliation'), Result FROM #Batch;

PRINT '=== 2. Exclusions and warnings (rows not loaded must be explained here) ===';
SELECT i.BatchID, i.TableName, i.IssueType, i.Reason, COUNT(*) AS Issues
FROM etl.DataIssue i
JOIN etl.LoadLog l ON l.RunID = i.RunID AND l.Status = 'Success' AND l.IsForced = 0
GROUP BY i.BatchID, i.TableName, i.IssueType, i.Reason
ORDER BY i.BatchID, i.TableName, i.IssueType;

SELECT order_status, COUNT(*) AS OrdersNotInFactSales
FROM src.Orders
WHERE CONVERT(DATETIME2(0), order_purchase_timestamp) >= '2017-01-01'
  AND CONVERT(DATETIME2(0), order_purchase_timestamp) <  '2018-09-01'
  AND order_status <> N'delivered'
GROUP BY order_status ORDER BY COUNT(*) DESC;

PRINT '=== 3. FactProductMonth versus a full recompute from FactSales ===';
WITH Recompute AS (
    SELECT ProductKey, PurchaseDateKey / 100 * 100 + 1 AS MonthStartDateKey, IsTestData,
           SUM(ItemSalesAmount) AS SalesAmount, SUM(FreightAmount) AS FreightAmount,
           SUM(CAST(Quantity AS INT)) AS ItemCount, COUNT(DISTINCT OrderID) AS DistinctOrderCount
    FROM dw.FactSales
    GROUP BY ProductKey, PurchaseDateKey / 100 * 100 + 1, IsTestData),
Stored AS (
    SELECT ProductKey, MonthStartDateKey, IsTestData, SalesAmount, FreightAmount, ItemCount, DistinctOrderCount
    FROM dw.FactProductMonth),
Diff AS (
    (SELECT * FROM Recompute EXCEPT SELECT * FROM Stored)
    UNION ALL
    (SELECT * FROM Stored EXCEPT SELECT * FROM Recompute))
INSERT #Check SELECT 'FactProductMonth = recompute', IIF(COUNT(*) = 0, 'PASS', 'FAIL') FROM Diff;

INSERT #Check
SELECT 'Real product-month rows = 60640',
       IIF(COUNT(*) = 60640, 'PASS', 'FAIL') FROM dw.FactProductMonth WHERE IsTestData = 0;

INSERT #Check
SELECT 'vwCategoryMonth totals = FactSales (real)',
       IIF((SELECT SUM(SalesAmount) FROM mart.vwCategoryMonth WHERE IsTestData = 0) = SUM(ItemSalesAmount)
           AND (SELECT SUM(ItemCount) FROM mart.vwCategoryMonth WHERE IsTestData = 0) = COUNT(*), 'PASS', 'FAIL')
FROM dw.FactSales WHERE IsTestData = 0;

INSERT #Check
SELECT 'Jan-Aug 2017 and Jan-Aug 2018 sales = reference',
       IIF(SUM(IIF([Year] = 2017, SalesAmount, 0)) = 2993456.13
           AND SUM(IIF([Year] = 2018, SalesAmount, 0)) = 7218125.12, 'PASS', 'FAIL')
FROM mart.vwCategoryMonth WHERE IsTestData = 0 AND [Month] <= 8;

PRINT '=== 4. Why product order counts cannot be added (Track B trap) ===';
SELECT (SELECT SUM(DistinctOrderCount) FROM dw.FactProductMonth  WHERE IsTestData = 0) AS SumOfProductOrderCounts,
       (SELECT SUM(DistinctOrderCount) FROM mart.vwCategoryMonth WHERE IsTestData = 0) AS SumOfCategoryOrderCounts,
       (SELECT COUNT(DISTINCT OrderID)  FROM dw.FactSales        WHERE IsTestData = 0) AS DistinctOrders;

SELECT * FROM #Check;
IF EXISTS (SELECT 1 FROM #Check WHERE Result = 'FAIL')
    THROW 50104, 'Reconciliation test failed.', 1;
GO

/* ==================== PART 2 of 4: SCD checks ==================== */
DROP TABLE IF EXISTS #Check, #Batch;
GO
/* SCD checks. Run after B3. */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
PRINT '=== LAB seller versions ===';
SELECT SellerKey, SellerID, City, State, OriginalSellerState, ValidFrom, ValidTo, IsCurrent, InsertedBatchID, LoadedAt
FROM dw.DimSeller WHERE SellerID = 'LAB_SELLER_01' ORDER BY ValidFrom;

PRINT '=== LAB facts and the seller version they use ===';
SELECT f.OrderID, f.PurchaseTimestamp, f.InsertedBatchID, f.SellerKey, s.State, s.ValidFrom, s.ValidTo
FROM dw.FactSales f JOIN dw.DimSeller s ON s.SellerKey = f.SellerKey
WHERE f.IsTestData = 1 ORDER BY f.PurchaseTimestamp;

SELECT CheckName, BadRows, IIF(BadRows = 0, 'PASS', 'FAIL') AS Result
INTO #Check
FROM (VALUES
 ('Sellers without exactly one current row',
  (SELECT COUNT(*) FROM (SELECT SellerID FROM dw.DimSeller GROUP BY SellerID
                         HAVING SUM(CAST(IsCurrent AS INT)) <> 1) x)),
 ('Overlapping effective periods',
  (SELECT COUNT(*) FROM dw.DimSeller a JOIN dw.DimSeller b ON b.SellerID = a.SellerID AND b.SellerKey > a.SellerKey
   WHERE a.ValidFrom < b.ValidTo AND b.ValidFrom < a.ValidTo)),
 ('Sellers whose OriginalSellerState differs between versions',
  (SELECT COUNT(*) FROM (SELECT SellerID FROM dw.DimSeller GROUP BY SellerID
                         HAVING COUNT(DISTINCT OriginalSellerState) > 1) x)),
 ('Real sellers with more than one version (static source)',
  (SELECT COUNT(*) FROM (SELECT SellerID FROM dw.DimSeller WHERE SellerID <> 'LAB_SELLER_01'
                         GROUP BY SellerID HAVING COUNT(*) > 1) x)),
 ('Facts outside their seller version period',
  (SELECT COUNT(*) FROM dw.FactSales f JOIN dw.DimSeller s ON s.SellerKey = f.SellerKey
   WHERE NOT (f.PurchaseTimestamp >= s.ValidFrom AND f.PurchaseTimestamp < s.ValidTo))),
 ('LAB_ORDER_01 and LAB_ORDER_03 not on the SP version',
  (SELECT COUNT(*) FROM dw.FactSales f JOIN dw.DimSeller s ON s.SellerKey = f.SellerKey
   WHERE f.OrderID IN ('LAB_ORDER_01', 'LAB_ORDER_03') AND s.State <> 'SP')),
 ('LAB_ORDER_02 not on the RJ version',
  (SELECT COUNT(*) FROM dw.FactSales f JOIN dw.DimSeller s ON s.SellerKey = f.SellerKey
   WHERE f.OrderID = 'LAB_ORDER_02' AND s.State <> 'RJ')),
 ('lab_training products without the corrected label',
  (SELECT COUNT(*) FROM dw.DimProduct WHERE CategoryCode = N'lab_training' AND CategoryLabelEN <> N'Training')),
 ('LAB products with more than one ProductKey',
  (SELECT COUNT(*) FROM (SELECT ProductID FROM dw.DimProduct GROUP BY ProductID HAVING COUNT(*) > 1) x))
) v (CheckName, BadRows);

SELECT * FROM #Check;
IF EXISTS (SELECT 1 FROM #Check WHERE Result = 'FAIL')
    THROW 50105, 'SCD test failed.', 1;
GO

/* ==================== PART 3 of 4: orphans and duplicates ==================== */
DROP TABLE IF EXISTS #Check, #Batch;
GO
/* Integrity checks: no orphans, no duplicates, calendar coverage, snowflake row counts. */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
SELECT CheckName, BadRows, IIF(BadRows = 0, 'PASS', 'FAIL') AS Result
INTO #Check
FROM (VALUES
 ('FactSales rows with a missing dimension member',
  (SELECT COUNT(*) FROM dw.FactSales f
   LEFT JOIN dw.DimDate d             ON d.DateKey = f.PurchaseDateKey
   LEFT JOIN dw.DimProduct p          ON p.ProductKey = f.ProductKey
   LEFT JOIN dw.DimCustomer c         ON c.CustomerKey = f.CustomerKey
   LEFT JOIN dw.DimSeller s           ON s.SellerKey = f.SellerKey
   LEFT JOIN dw.DimDeliveryLocation l ON l.DeliveryLocationKey = f.DeliveryLocationKey
   WHERE d.DateKey IS NULL OR p.ProductKey IS NULL OR c.CustomerKey IS NULL
      OR s.SellerKey IS NULL OR l.DeliveryLocationKey IS NULL)),
 ('Duplicate (OrderID, OrderItemID) in FactSales',
  (SELECT COUNT(*) FROM (SELECT OrderID, OrderItemID FROM dw.FactSales
                         GROUP BY OrderID, OrderItemID HAVING COUNT(*) > 1) x)),
 ('Duplicate grain in FactProductMonth',
  (SELECT COUNT(*) FROM (SELECT ProductKey, MonthStartDateKey, IsTestData FROM dw.FactProductMonth
                         GROUP BY ProductKey, MonthStartDateKey, IsTestData HAVING COUNT(*) > 1) x)),
 ('FactProductMonth keys that are not the first day of a month',
  (SELECT COUNT(*) FROM dw.FactProductMonth m JOIN dw.DimDate d ON d.DateKey = m.MonthStartDateKey
   WHERE d.[Day] <> 1)),
 ('Order, delivery or review dates missing from DimDate',
  (SELECT COUNT(*) FROM (
       SELECT CAST(PurchaseTimestamp AS DATE) AS D FROM stg.vwOrders
       UNION SELECT CAST(ApprovedAt AS DATE)  FROM stg.vwOrders
       UNION SELECT CAST(CarrierAt AS DATE)   FROM stg.vwOrders
       UNION SELECT CAST(DeliveredAt AS DATE) FROM stg.vwOrders
       UNION SELECT CAST(EstimatedAt AS DATE) FROM stg.vwOrders
       UNION SELECT CAST(CreatedAt AS DATE)   FROM stg.vwReviews
       UNION SELECT CAST(AnsweredAt AS DATE)  FROM stg.vwReviews) x
   WHERE x.D IS NOT NULL AND NOT EXISTS (SELECT 1 FROM dw.DimDate d WHERE d.DateValue = x.D))),
 ('Real facts purchased outside 2017-01-01 to 2018-08-31',
  (SELECT COUNT(*) FROM dw.FactSales
   WHERE PurchaseTimestamp < '2017-01-01' OR PurchaseTimestamp >= '2018-09-01')),
 ('Facts from orders that are not delivered',
  (SELECT COUNT(*) FROM dw.FactSales f
   WHERE f.IsTestData = 0 AND NOT EXISTS (SELECT 1 FROM src.Orders o
                                          WHERE o.order_id = f.OrderID AND o.order_status = N'delivered'))),
 ('Snowflake view row count different from FactSales',
  ABS((SELECT COUNT(*) FROM sf.vwFactSales) - (SELECT COUNT(*) FROM dw.FactSales))),
 ('Products missing in the snowflake',
  (SELECT COUNT(*) FROM dw.DimProduct p
   WHERE NOT EXISTS (SELECT 1 FROM sf.DimProduct s WHERE s.ProductKey = p.ProductKey)))
) v (CheckName, BadRows);

SELECT * FROM #Check;

PRINT '=== Information: facts that use an unknown member (key 0) ===';
SELECT SUM(IIF(ProductKey = 0, 1, 0)) AS UnknownProduct, SUM(IIF(CustomerKey = 0, 1, 0)) AS UnknownCustomer,
       SUM(IIF(SellerKey = 0, 1, 0)) AS UnknownSeller, SUM(IIF(DeliveryLocationKey = 0, 1, 0)) AS UnknownLocation
FROM dw.FactSales;

PRINT '=== Load log ===';
SELECT RunID, BatchID, IsForced, Status, StartTime, EndTime, RowsStaged, RowsInserted, RowsUpdated, RowsRejected, ErrorText
FROM etl.LoadLog ORDER BY RunID;

IF EXISTS (SELECT 1 FROM #Check WHERE Result = 'FAIL')
    THROW 50106, 'Integrity test failed.', 1;
GO

/* ==================== PART 4 of 4: bad rows are rejected ==================== */
DROP TABLE IF EXISTS #Check, #Batch;
GO
/* Negative data-quality test: bad rows go into staging as a fake batch 99.
   Validation must reject them. Everything is rolled back, so nothing stays in the database. */
USE OlistDW_Project;
GO
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
GO
DECLARE @Found TABLE (TableName NVARCHAR(128), SourceKey NVARCHAR(200), IssueType VARCHAR(20), Reason NVARCHAR(400));

BEGIN TRANSACTION;

INSERT stg.Orders (order_id, customer_id, order_status, order_purchase_timestamp,
                   BatchID, ChangeSeq, DupNo, Operation, IsTestData)
VALUES (N'BAD_ORDER', N'BAD_CUST', N'delivered', N'2017-01-10 10:00:00', 99, 99000, 1, 'insert', 1);

INSERT stg.OrderItems (order_id, order_item_id, price, freight_value, BatchID, ChangeSeq, DupNo, Operation, IsTestData)
VALUES (N'BAD_ORDER', N'1', NULL,   N'1.00', 99, 99000, 1, 'insert', 1),   -- missing amount
       (N'NO_PARENT', N'1', N'10',  N'1.00', 99, 99000, 1, 'insert', 1),   -- no parent order
       (N'BAD_ORDER', N'2', N'-5',  N'1.00', 99, 99000, 1, 'insert', 1);   -- negative amount

INSERT stg.Payments (order_id, payment_sequential, payment_value, BatchID, ChangeSeq, DupNo, Operation, IsTestData)
VALUES (N'BAD_ORDER', N'1', N'10', 99, 99000, 1, 'insert', 1),             -- conflicting duplicate
       (N'BAD_ORDER', N'1', N'20', 99, 99000, 2, 'insert', 1);

INSERT stg.Sellers (seller_id, seller_city, seller_state, BatchID, ChangeSeq, DupNo, Operation, IsTestData)
VALUES (N'BAD_SELLER', N'sao paulo', N'SP', 99, 99000, 1, 'insert', 1),    -- exact duplicate
       (N'BAD_SELLER', N'sao paulo', N'SP', 99, 99000, 2, 'insert', 1);

INSERT stg.Reviews (review_id, order_id, review_score, BatchID, ChangeSeq, DupNo, Operation, IsTestData)
VALUES (N'BAD_REVIEW', N'BAD_ORDER', N'7', 99, 99000, 1, 'insert', 1);     -- score out of range

EXEC etl.usp_ValidateBatch @BatchID = 99, @RunID = 0;

INSERT @Found SELECT TableName, SourceKey, IssueType, Reason FROM etl.DataIssue WHERE BatchID = 99;

ROLLBACK TRANSACTION;

SELECT * FROM @Found ORDER BY TableName, SourceKey;

SELECT CheckName, Expected, Actual, IIF(Expected = Actual, 'PASS', 'FAIL') AS Result
INTO #Check
FROM (VALUES
 ('Items rejected',                    3, (SELECT COUNT(*) FROM @Found WHERE TableName = N'stg.OrderItems' AND IssueType = 'REJECT')),
 ('Conflicting payments rejected',     2, (SELECT COUNT(*) FROM @Found WHERE TableName = N'stg.Payments' AND IssueType = 'REJECT')),
 ('Exact duplicate seller collapsed',  1, (SELECT COUNT(*) FROM @Found WHERE TableName = N'stg.Sellers' AND IssueType = 'DUPLICATE')),
 ('Invalid review rejected',           1, (SELECT COUNT(*) FROM @Found WHERE TableName = N'stg.Reviews' AND IssueType = 'REJECT')),
 ('Test rows left after rollback',     0, (SELECT COUNT(*) FROM etl.vwBatchManifest WHERE BatchID = 99))
) v (CheckName, Expected, Actual);

SELECT * FROM #Check;
IF EXISTS (SELECT 1 FROM #Check WHERE Result = 'FAIL')
    THROW 50107, 'Negative data-quality test failed.', 1;
GO
